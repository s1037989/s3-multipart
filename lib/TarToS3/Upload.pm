package TarToS3::Upload;
use Mojo::Base -base, -signatures;
use Mojo::Promise;
use Mojo::Util qw(b64_encode xml_escape);
use TarToS3::S3;

has [qw(s3 part_bytes progress)];

sub run_p ($self, $entries, $readers) {
  my @free   = @$readers;
  my $failed = 0;
  return Mojo::Promise->map(
    {concurrency => scalar @free},
    sub ($entry) {
      my $reader = pop @free;
      $self->progress->begin($entry);
      return $self->upload_member_p($entry, $reader)->then(sub ($status) {
        $entry->{status}    = $status;
        $entry->{confirmed} = $entry->{size};
      })->catch(sub ($err) {

        # A failed file remains resumable. Let the other files finish.
        $entry->{status} = 'failed';
        $entry->{error}  = "$err";
        $failed++;
      })->then(sub (@) {
        $entry->{current} = 0;
        $self->progress->finish($entry);
        push @free, $reader;
        return ();
      });
    },
    @$entries
  )->then(sub (@) { return $failed });
}

sub upload_member_p ($self, $entry, $reader) {
  my $key = $entry->{key};
  return $self->s3->request_p({method => 'HEAD', key => $key})->then(sub ($object) {
    return 'skipped' if $object;
    return $self->multipart_p($entry, $reader);
  });
}

sub multipart_p ($self, $e, $reader) {
  my $key   = $e->{key};
  my $count = int(($e->{size} + $self->part_bytes - 1) / $self->part_bytes) || 1;
  die "More than 10000 parts. Increase --part-mib\n" if $count > 10000;

  my $upload;
  return $reader->ask_p(1, 'open', $e->{input} // 0)->then(sub ($ok) {
    $e->{status} = 'looking up';
    return $self->s3->uploads_p($key);
  })->then(sub ($ids) {
    die "Multiple active uploads for this key. Resolve the ambiguity in S3 first.\n" if @$ids > 1;
    return $self->_create_p($e) unless @$ids;
    $e->{status} = 'resuming';
    return ($ids->[0], 1);
  })->then(
    sub ($id, $resume = 0) {
      die "Empty upload ID\n" unless length $id;
      $upload = $id;
      return {} unless $resume;
      return $self->s3->parts_p($key, $upload);
    }
  )->then(sub ($parts) {
    return $self->_transfer_p($e, $reader, $upload, $parts, $count);
  })->then(sub ($parts) {
    return $self->_complete_p($e, $reader, $upload, $parts);
  });
}

sub _create_p ($self, $e) {
  $e->{status} = 'creating';
  return $self->s3->request_p({
    method  => 'POST',
    key     => $e->{key},
    query   => {uploads => ''},
    root    => 'InitiateMultipartUploadResult',
    headers =>
      {'X-Amz-Checksum-Algorithm' => 'SHA256', 'Content-Type' => 'application/octet-stream'}
  })->then(sub ($xml) {
    return TarToS3::S3::value($xml, 'UploadId');
  });
}

# Each object occupies just one map slot. Start its next part only after
# the previous part has been checked or acknowledged.
sub _transfer_p ($self, $e, $reader, $upload, $parts, $count) {
  die "Remote part beyond end of input\n" if grep { $_ > $count } keys %$parts;
  my $number = 0;
  my $step   = sub {
    my $next = __SUB__;
    return $parts if ++$number > $count;
    my $start  = ($number - 1) * $self->part_bytes;
    my $size   = $number == $count ? $e->{size} - $start : $self->part_bytes;
    my $pos    = $e->{offset} + $start;
    my $stored = $parts->{$number};
    $e->{status} = $stored ? 'verifying' : 'hashing';

    return $reader->ask_p(64, 'hash', $pos, $size, $e->{source})->then(sub ($hex) {
      my $sha = b64_encode(pack('H*', $hex), '');
      if ($stored && $stored->{size} == $size && length($stored->{etag}) && $stored->{sha} eq $sha)
      {
        $e->{reused}++;
        return $stored;
      }
      $e->{status} = "part $number/$count";
      my $part = {pos => $pos, size => $size, reader => $reader, entry => $e};
      return $self->_put_part_p($part, $upload, $number, $hex, $sha);
    })->then(sub ($part) {
      $parts->{$number} = $part;
      $e->{current} = 0;
      $e->{confirmed} += $size;
      return $next->();
    });
  };
  return $step->();
}

sub _put_part_p ($self, $part, $upload, $num, $hex, $sha) {
  return $self->s3->request_p({
    method  => 'PUT',
    key     => $part->{entry}{key},
    query   => {partNumber              => $num, uploadId => $upload},
    headers => {'X-Amz-Checksum-Sha256' => $sha},
    hex     => $hex,
    part    => $part
  })->then(sub ($res) {
    my $etag = $res->headers->etag;
    die "Missing ETag for part $num\n" unless length $etag;
    die "S3 checksum mismatch for part $num\n"
      unless ($res->headers->header('x-amz-checksum-sha256') // '') eq $sha;
    return {sha => $sha, etag => $etag, size => $part->{size}};
  });
}

sub _complete_p ($self, $e, $reader, $upload, $parts) {
  $e->{status} = 'completing';
  return $reader->ask_p(1, 'check')->then(sub ($ok) {
    my $body = '<CompleteMultipartUpload xmlns="http://s3.amazonaws.com/doc/2006-03-01/">';
    for my $num (sort { $a <=> $b } keys %$parts) {
      my $p = $parts->{$num};
      $body
        .= '<Part><ETag>'
        . xml_escape($p->{etag})
        . "</ETag><PartNumber>$num</PartNumber>"
        . "<ChecksumSHA256>$p->{sha}</ChecksumSHA256></Part>";
    }
    $body .= '</CompleteMultipartUpload>';
    my $headers = {'Content-Type' => 'application/xml'};
    $headers->{'If-None-Match'} = '*';
    return $self->s3->request_p({
      method  => 'POST',
      key     => $e->{key},
      query   => {uploadId => $upload},
      headers => $headers,
      body    => $body,
      root    => 'CompleteMultipartUploadResult'
    });
  })->then(sub ($xml) {
    die "Completion returned no ETag\n" unless length TarToS3::S3::value($xml, 'ETag');
    return 'complete';
  });
}

1;
