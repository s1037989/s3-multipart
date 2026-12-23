package TarToS3::S3;
use Mojo::Base -base, -signatures;
use Digest::SHA qw(sha256_hex);
use Encode      qw(encode decode FB_CROAK);
use Mojo::DOM;
use Mojo::IOLoop;
use Mojo::Promise;
use Mojo::Util   qw(url_escape url_unescape);
use Scalar::Util qw(weaken);
use TarToS3::Signer;

has [qw(base config trace_head)];
has retries => 4;
has ua      => sub {
  my $ua
    = TarToS3::Signer->new->insecure(0)
    ->max_redirects(0)
    ->request_timeout(0)
    ->inactivity_timeout(120)
    ->max_response_size(4 * 1024 * 1024);
  return $ua;
};

sub _escape ($s) { url_escape(encode('UTF-8', $s)) }

sub _args ($self, $r, $xml) {
  my $query   = $r->{query} // {};
  my $q       = join '&', map { _escape($_) . '=' . _escape($query->{$_}) } sort keys %$query;
  my $key     = join '/', map { _escape($_) } split m{/}, $r->{key} // '', -1;
  my $url     = $self->base . "/$key" . (length($q) ? "?$q" : '');
  my %headers = %{$r->{headers} // {}};
  my %auth    = (
    %{$self->config},
    service        => 's3',
    expires        => 0,
    hashed_payload => $r->{hex} // sha256_hex($r->{body} // '')
  );
  $headers{'X-Amz-Security-Token'} = $auth{session_token} if length $auth{session_token};
  return ($url, \%headers, awssig4 => \%auth, sub ($tx) { _prepare($tx, $r, $xml) });
}

sub _prepare ($tx, $r, $xml) {
  my $req = $tx->req;
  $tx->res->content->auto_upgrade(0)
    ->unsubscribe('read')
    ->on(read => sub ($content, $bytes) { $$xml .= $bytes });
  $req->body($r->{body}) if defined $r->{body};
  if (my $part = $r->{part}) {
    $req->headers->content_length($part->{size});
    $part->{entry}{current} = 0;
    _stream($tx, $part) if $part->{size};
  }
}

sub _stream ($tx, $part) {
  my $content = $tx->req->content;
  $content->write(undef);
  my $busy;
  weaken(my $weak = $tx);

  # Mojo requests more bytes only when the previous socket write drains.
  $content->on(
    drain => sub ($content, $offset) {
      return if $busy || !$weak || $weak->is_finished;
      $part->{entry}{current} = $offset;
      my $left = $part->{size} - $offset;
      return unless $left > 0;
      my $len = $left < 131072 ? $left : 131072;
      $busy = 1;
      $part->{pending}
        = $part->{reader}->ask_p($len, 'read', $part->{pos} + $offset, $len)->then(sub ($bytes) {
        $busy = 0;
        return if !$weak || $weak->is_finished;
        $content->write($bytes);
        $weak->resume;
        return ();
        })->catch(sub ($error) {
        $part->{disk_error} = $error;
        if ($weak && !$weak->is_finished) {
          my $stream = Mojo::IOLoop->stream($weak->connection);
          $stream->close if $stream;
        }
        return ();
        });
    }
  );
}

sub _parse ($r, $tx, $body) {
  my $res    = $tx->res;
  my $status = $res->code // 0;
  my $xml    = Mojo::DOM->new->xml(1)->parse($body);
  my $err    = $xml->at('Error');
  if (!$res->is_success || $err) {
    my $code = $err && $err->at('Code') ? $err->at('Code')->text : 'HTTPError';
    my $id   = $res->headers->header('x-amz-request-id') // '-';
    die "$r->{method} HTTP $status $code (request $id)\n";
  }
  return $res if $r->{method} eq 'PUT';
  die "Invalid $r->{root} response\n" unless $xml->at($r->{root});
  return $xml;
}

sub request_p ($self, $r, $try = 0) {
  my $method  = $r->{method};
  my $xml     = '';
  my $trace   = $method eq 'HEAD' && $self->trace_head;
  my $key     = $r->{key} // '';
  my $attempt = $try + 1;
  warn "HEAD $key attempt $attempt started\n" if $trace;
  return Mojo::Promise->resolve->then(sub {
    my @args = $self->_args($r, \$xml);
    my $ua   = $self->ua;
    return $ua->head_p(@args) if $method eq 'HEAD';
    return $ua->get_p(@args)  if $method eq 'GET';
    return $ua->put_p(@args)  if $method eq 'PUT';
    return $ua->post_p(@args) if $method eq 'POST';
    die "Unsupported method $method\n";
  })->catch(sub ($err) {
    warn "HEAD $key failed: Transport: $err\n" if $trace;
    die "Transport: $method $err\n";
  })->then(sub ($tx) {
    return _parse($r, $tx, $xml) unless $method eq 'HEAD';
    my $res  = $tx->result;
    my $id   = $res->headers->header('x-amz-request-id') // '-';
    my $code = $res->code                                // 0;
    warn "HEAD $key HTTP $code (request $id)\n" if $trace;
    return undef                                if $code == 404;
    die "HEAD HTTP $code (request $id)\n" unless $code == 200;
    return $res;
  })->catch(sub ($error) {
    my $part = $r->{part} // {};

    # A server can reject a request while one disk read is still outstanding.
    return ($part->{pending} // Mojo::Promise->resolve)->then(sub (@) {
      die $part->{disk_error} if $part->{disk_error};
      die $error
        unless $try < $self->retries
        && $r->{method} =~ /^(?:HEAD|GET|PUT)$/
        && $error =~ /^(?:Transport:|\w+ HTTP (?:408|429|5\d\d|400 RequestTimeout))/;
      my $delay = 0.3 * (2**$try) + rand(0.3);
      return Mojo::Promise->timer($delay)->then(sub (@) { $self->request_p($r, $try + 1) });
    });
  });
}

sub value ($node, $name) {
  my $child = $node->at($name) or die "Missing S3 field $name\n";
  return $child->text;
}

sub _key ($node, $name) {
  my $s     = value($node, $name);
  my $bytes = url_unescape($s);
  return decode('UTF-8', $bytes, FB_CROAK);
}

# A prefix filter can also return longer keys. Only exact matches count.
sub uploads_p ($self, $prefix) {
  my $q = {uploads => '', prefix => $prefix, 'encoding-type' => 'url', 'max-uploads' => 100};
  my @uploads;
  my $page = sub {
    my $next = __SUB__;
    return $self->request_p({method => 'GET', query => $q, root => 'ListMultipartUploadsResult'})
      ->then(sub ($xml) {
      for my $node ($xml->find('Upload')->each) {
        my $key = _key($node, 'Key');
        next unless $key eq $prefix;
        push @uploads, value($node, 'UploadId');
      }
      return \@uploads if value($xml, 'IsTruncated') eq 'false';
      die "Invalid upload pagination flag\n" unless value($xml, 'IsTruncated') eq 'true';
      my $key = _key($xml, 'NextKeyMarker');
      my $id  = value($xml, 'NextUploadIdMarker');
      die "Stalled upload pagination\n"
        if ($q->{'key-marker'} // '') eq $key && ($q->{'upload-id-marker'} // '') eq $id;
      @$q{qw(key-marker upload-id-marker)} = ($key, $id);
      return $next->();
      });
  };
  return $page->();
}

sub parts_p ($self, $key, $upload) {
  my $q = {uploadId => $upload, 'max-parts' => 100};
  my %parts;
  my $page = sub {
    my $next = __SUB__;
    return $self->request_p({method => 'GET', key => $key, query => $q, root => 'ListPartsResult'})
      ->then(sub ($xml) {
      die "Resume requires an upload initiated with SHA256 checksums\n"
        unless $xml->at('ChecksumAlgorithm') && value($xml, 'ChecksumAlgorithm') eq 'SHA256';
      for my $node ($xml->find('Part')->each) {
        my $num = value($node, 'PartNumber');
        die "Invalid S3 part number\n"
          unless $num =~ /^[1-9][0-9]*$/ && $num <= 10000 && !$parts{$num};
        die "Missing or invalid size of part $num\n" unless value($node, 'Size') =~ /\A[0-9]+\z/;
        $parts{$num} = {
          size => value($node, 'Size'),
          etag => $node->at('ETag')           ? value($node, 'ETag')           : '',
          sha  => $node->at('ChecksumSHA256') ? value($node, 'ChecksumSHA256') : ''
        };
      }
      return \%parts if value($xml, 'IsTruncated') eq 'false';
      die "Invalid part pagination flag\n" unless value($xml, 'IsTruncated') eq 'true';
      my $marker = value($xml, 'NextPartNumberMarker');
      die "Stalled part pagination\n" unless $marker > ($q->{'part-number-marker'} // 0);
      $q->{'part-number-marker'} = $marker;
      return $next->();
      });
  };
  return $page->();
}

1;
