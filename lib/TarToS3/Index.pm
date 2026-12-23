package TarToS3::Index;
use Mojo::Base -strict, -signatures;

use Digest::SHA qw(sha256_hex);
use Encode      qw(decode encode FB_CROAK LEAVE_SRC);
use Mojo::Tar 0.01;
use Mojo::IOLoop::Subprocess;
use Time::HiRes ();

sub identity ($fh) {
  my @s = Time::HiRes::stat($fh) or die "stat: $!\n";
  return sha256_hex(join ':', @s[0, 1, 7], map { sprintf '%.9f', $s[$_] } 9, 10);
}

sub scan ($archive, $prefix, $emit) {
  open my $fh, '<:raw', $archive or die "Open tar: $!\n";
  my $id  = identity($fh);
  my $tar = Mojo::Tar->new;
  my %keys;
  $tar->on(
    member => sub ($tar, $file) {
      my $path  = decode('UTF-8', $file->path, FB_CROAK | LEAVE_SRC);
      my $entry = {
        path   => $path,
        header => $file->header_offset,
        offset => $file->data_offset,
        size   => $file->size,
        type   => $file->type
      };
      if ($file->is_file) {
        my $pos = $file->header_offset;
        $path =~ s!\A(?:\./)+!!;
        die "Unsafe path at $pos\n"
          if !length($path) || $path =~ m{(?:\A|/)\.{0,2}(?:/|\z)|[\x00-\x1f\x7f]};
        my $key = $prefix . $path;
        die "Key exceeds 1024 bytes at $pos\n" if length(encode('UTF-8', $key)) > 1024;
        die "Duplicate key at $pos\n"          if $keys{$key}++;
        $entry->{key}    = $key;
        $entry->{source} = sha256_hex(join ':', $id, $file->data_offset, $file->size);
      }
      $emit->($entry);
    }
  );
  $tar->scan($fh);
  die "Archive changed while indexing\n" unless identity($fh) eq $id;
  return $id;
}

sub scan_p ($path, $prefix, $emit) {
  my $job = Mojo::IOLoop::Subprocess->new;
  my $error;
  $job->on(
    progress => sub ($job, $batch) {
      return if $error;
      eval { $emit->($_) for @$batch; 1 } or $error = $@;
    }
  );
  return $job->run_p(sub ($job) {
    my @batch;
    my $id = scan(
      $path, $prefix,
      sub ($entry) {
        push @batch, $entry;
        if (@batch >= 128) { $job->progress(\@batch); @batch = () }
      }
    );
    $job->progress(\@batch) if @batch;
    return $id;
  })->then(sub ($id) {
    die $error if $error;
    return $id;
  });
}

1;
