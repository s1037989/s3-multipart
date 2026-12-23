use Mojo::Base -strict, -signatures;
use Mojolicious;
use Mojo::Server::Daemon;
use Mojo::Util  qw(b64_encode url_escape url_unescape xml_escape);
use Digest::SHA qw(sha256_hex hmac_sha256 hmac_sha256_hex);
use Mojo::DOM;

# Local test fixture: consume request chunks into a digest, retaining only
# control XML. No AWS requests are made and no file payloads are stored.
my $app = Mojolicious->new;
$app->log->level('fatal');
my $address = 'http://127.0.0.1:0';
if (my $dir = $ENV{TAR_TEST_TLS_DIR}) {
  $address = "https://127.0.0.1:0?cert=$dir/cert.pem&key=$dir/key.pem";
}
my $server = Mojo::Server::Daemon->new(app => $app, silent => 1, listen => [$address]);
my ($head_retry, $head_drop);
my (%active, %objects, $seq, $fail, $retry, $embedded);
open my $log, '>>', $ARGV[0] or die $!;
$log->autoflush(1);

sub verify ($req, $hex) {
  my $h = $req->headers;
  die 'payload' unless $h->header('x-amz-content-sha256') eq $hex;
  die 'token'   unless $h->header('x-amz-security-token') eq 'testtoken';
  my ($day, $signed, $signature)
    = $h->authorization
    =~ m{^AWS4-HMAC-SHA256 Credential=test/(\d+)/us-east-1/s3/aws4_request, SignedHeaders=([a-z0-9;-]+), Signature=([a-f0-9]+)$}
    or die 'authorization';
  my $date  = $h->header('x-amz-date');
  my @names = split /;/, $signed;
  die 'headers' unless join(';', sort @names) eq $signed && $signed =~ /x-amz-security-token/;
  my $headers = join '', map { $_ . ':' . $h->header($_) . "\n" } @names;
  my $url     = $req->url;
  my $path  = join '/', map { url_escape(url_unescape($_)) } split m{/}, $url->path->to_string, -1;
  my $query = join '&', sort split /&/, $url->query->to_string;
  die 'query' if $query =~ /[+ ]/;
  my $canonical = join "\n", $req->method, $path, $query, $headers, $signed, $hex;
  my $scope     = "$day/us-east-1/s3/aws4_request";
  my $key       = 'AWS4secret';
  $key = hmac_sha256($_, $key) for split m{/}, $scope;
  my $expected
    = hmac_sha256_hex(join("\n", 'AWS4-HMAC-SHA256', $date, $scope, sha256_hex($canonical)), $key);
  die 'signature' unless $expected eq $signature;
}

$app->hook(
  after_build_tx => sub ($tx, $app) {
    my $req = $tx->req->max_message_size(6 * 1024**3);
    my $sha = $req->{digest} = Digest::SHA->new(256);
    $req->content->unsubscribe('read')->on(
      read => sub ($content, $chunk) {
        $sha->add($chunk);
        $content->{xml} .= $chunk if ($content->headers->content_type // '') eq 'application/xml';
      }
    );
  }
);
$server->unsubscribe('request')->on(
  request => sub ($server, $tx) {
    my $req    = $tx->req;
    my $res    = $tx->res;
    my $h      = $req->headers;
    my $method = $req->method;
    my $path   = $req->url->path->to_string;
    my $query  = $req->url->query;
    my $key    = $path =~ s{^/testing/}{}r;
    my $hex    = $req->{digest}->hexdigest;
    my $send
      = sub ($status, $body = '') { $res->code($status)->body($body); $tx->resume; return () };
    eval { verify($req, $hex); 1 } or do {
      print $log "VERIFY ERROR $@\n";
      return $send->(403, '<Error><Code>SignatureDoesNotMatch</Code></Error>');
    };
    my $id   = $query->param("uploadId");
    my $part = $query->param("partNumber") // "-";
    print $log "$method $key $part $hex\n";

    if ($method eq 'HEAD') {
      if ($key eq 'batch/slow' && !$objects{$key}) {
        Mojo::IOLoop->timer(1.2 => sub { print $log "RELEASE $key\n"; $send->(404) });
        return;
      }
      if ($key eq 'batch/drop' && !$head_drop++) {
        Mojo::IOLoop->stream($tx->connection)->close;
        return;
      }
      if ($key eq 'batch/denied') {
        $res->headers->header('x-amz-request-id' => 'test-denied');
        return $send->(403);
      }
      return $send->(503) if $key eq 'batch/transient' && !$head_retry++;

      return $send->(404) unless my $obj = $objects{$key};
      $res->headers->content_length($obj->{size});
      return $send->(200);
    }
    if ($method eq 'GET' && !defined $id) {
      die 'missing uploads subresource' unless defined $query->param('uploads');
      my $body  = '<ListMultipartUploadsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">';
      my $first = !defined $query->param('key-marker');
      if ($first) {
        $body
          .= '<IsTruncated>true</IsTruncated><NextKeyMarker>aa%2B%20x</NextKeyMarker><NextUploadIdMarker>a+/=</NextUploadIdMarker>';
      }
      else {
        die 'bad markers'
          unless $query->param('key-marker') eq 'aa+ x'
          && $query->param('upload-id-marker') eq 'a+/=';
        $body .= '<IsTruncated>false</IsTruncated>';

        # An unrelated longer key is never a match, even on an otherwise empty page.
        $body
          .= '<Upload><Key>import/resume%20%2B%25%23.bak</Key><UploadId>wrong</UploadId></Upload>';
        for my $uid (sort keys %active) {
          $body .= "<Upload><Key>$active{$uid}{key}</Key><UploadId>$uid</UploadId></Upload>";
        }
      }
      return $send->(200, $body . '</ListMultipartUploadsResult>');
    }
    if ($method eq 'POST' && !defined $id) {
      die 'missing uploads subresource' unless defined $query->param('uploads');
      die 'bad checksum selection'      unless $h->header('x-amz-checksum-algorithm') eq 'SHA256';
      my $uid = 'test+/=' . ++$seq;
      $active{$uid} = {key => $key, parts => {}};
      return $send->(
        200,
        "<InitiateMultipartUploadResult><UploadId>$uid</UploadId></InitiateMultipartUploadResult>"
      );
    }
    my $u = $active{$id} or return $send->(404, '<Error><Code>NoSuchUpload</Code></Error>');
    die 'wrong upload' unless $u->{key} eq $key;
    my $parts = $u->{parts};
    if ($method eq 'GET') {
      my $body   = '<ListPartsResult><ChecksumAlgorithm>SHA256</ChecksumAlgorithm>';
      my $marker = $query->param('part-number-marker') // 0;
      my @n      = grep { $_ > $marker } sort { $a <=> $b } keys %$parts;
      if (@n) {
        my $n = shift @n;
        my $p = $parts->{$n};
        $body
          .= "<Part><PartNumber>$n</PartNumber><ETag>&quot;p$n&quot;</ETag><ChecksumSHA256>$p->{sha}</ChecksumSHA256><Size>$p->{size}</Size></Part>";
        $body .= "<NextPartNumberMarker>$n</NextPartNumberMarker>";
      }
      $body .= '<IsTruncated>' . (@n ? 'true' : 'false') . '</IsTruncated></ListPartsResult>';
      return $send->(200, $body);
    }
    if ($method eq 'PUT') {
      my $sha = b64_encode(pack('H*', $hex), '');
      return $send->(400, '<Error><Code>BadDigest</Code></Error>')
        unless $h->header('x-amz-checksum-sha256') eq $sha;
      if ($key =~ /resume/ && $part == 3 && !$fail++) {
        return $send->(400, '<Error><Code>InjectedFailure</Code></Error>');
      }
      if ($key =~ /retry/ && !$retry++) {
        return $send->(503, '<Error><Code>SlowDown</Code></Error>');
      }
      $parts->{$part} = {size => $h->content_length, sha => $sha};
      $res->headers->etag(qq{"p$part"})->header('x-amz-checksum-sha256' => $sha);
      return $send->(200);
    }
    die 'unsafe overwrite' unless ($h->header('If-None-Match') // '') eq '*';
    my $xml = Mojo::DOM->new->xml(1)->parse($req->content->{xml});
    my ($total, $num) = (0, 0);
    for my $node ($xml->find('Part')->each) {
      my $p = $parts->{++$num};
      die "bad completion"
        unless $node->at('ETag')->text eq qq{"p$num"}
        && $node->at('PartNumber')->text == $num
        && $node->at('ChecksumSHA256')->text eq $p->{sha};
      $total += $p->{size};
    }
    die 'no parts' unless $num && $num == scalar keys %$parts;
    if ($key =~ /embedded/ && !$embedded++) {
      return $send->(200, " \n<Error><Code>InternalError</Code></Error>");
    }
    $objects{$key} = {size => $total};
    delete $active{$id};
    print $log "ACTIVE " . scalar(keys %active) . "\n";
    print $log "DONE $key $total\n";
    return $send->(
      200, '<CompleteMultipartUploadResult><ETag>"object"</ETag></CompleteMultipartUploadResult>'
    );
  }
);
$server->start;
$| = 1;
say $server->ports->[0];
$server->run;
