use Test2::V0;
use File::Temp qw(tempfile);
use Fcntl      qw(SEEK_SET SEEK_CUR);
use Mojo::Tar::File;

# Record reads on the archive descriptor in this test only.
my ($watch, @reads);

BEGIN {
  *CORE::GLOBAL::sysread = sub (*\$$;$) {
    my ($fh, $buf, $length, $offset) = @_;
    push @reads, [0 + sysseek($fh, 0, SEEK_CUR), $length]
      if defined $watch && fileno($fh) == $watch;
    return CORE::sysread($fh, $$buf, $length, $offset // 0);
  };
}

use Mojo::Base -strict, -signatures;
use Mojo::Tar;

sub header ($name, $size, $type = '0') {
  return Mojo::Tar::File->new(path => $name, size => $size, type => $type)->to_header;
}

sub archive ($bytes) {
  my ($fh) = tempfile(UNLINK => 1);
  binmode $fh;
  syswrite($fh, $bytes) == length($bytes) or die $!;
  return $fh;
}

my $end = Mojo::Tar->TAR_BLOCK_PAD x 2;
subtest 'scan only reads metadata' => sub {
  my $fh  = archive(header('first', 513) . ('x' x 1024) . header('empty', 0) . $end);
  my $tar = Mojo::Tar->new;
  my @files;
  $tar->on(member     => sub ($tar, $file) { push @files, $file });
  $tar->on(extracting => sub { die 'unexpected extraction' });
  $tar->on(extracted  => sub { die 'unexpected extraction' });
  {
    no warnings 'redefine';
    local *Mojo::Tar::File::asset = sub { die 'unexpected asset' };
    $watch = fileno $fh;
    is $tar->scan($fh), exact_ref($tar), 'chainable';
    undef $watch;
  }
  is \@reads, [[0, 512], [1536, 512], [2048, 512], [2560, 512]], 'only headers and end blocks read';
  ok $tar->is_complete, 'complete';
  is $tar->files->size,                  0,                 'no retained files';
  is [map { $_->path } @files],          [qw(first empty)], 'one event per member';
  is [map { $_->header_offset } @files], [0, 1536],         'header offsets';
  is [map { $_->data_offset } @files],   [512, 2048],       'data offsets';
  is [map { $_->size } @files],          [513, 0],          'payload lengths';
  is 0 + sysseek($fh, 0, SEEK_CUR),      3072,              'position after end blocks';
};

subtest 'scan and extract resolve the same names and sizes' => sub {
  my $name = 'x' x 101;
  my $meta = "10 size=3\n";
  my $raw
    = header('PaxHeader', length($meta), 'x')
    . pack('a512', $meta)
    . header('././@LongLink', 102, 'L')
    . pack('a512', $name)
    . header('short', 0)
    . pack('a512', 'abc')
    . header('dir/', 0, 5)
    . $end;
  my @members;
  my $tar = Mojo::Tar->new;
  $tar->on(member => sub ($tar, $file) { push @members, $file });
  $tar->scan(archive($raw));
  is scalar @members,            2,     'extension records hidden';
  is $members[0]->path,          $name, 'GNU path';
  is $members[0]->size,          3,     'pax size overrides placeholder';
  is $members[0]->header_offset, 2048,  'actual header after metadata';
  is $members[0]->data_offset,   2560,  'data offset after metadata';
  ok $members[0]->is_file,  'regular file';
  ok !$members[1]->is_file, 'directory';
  my $reader = Mojo::Tar->new;
  $reader->extract(substr $raw, 0, 31, '') while length $raw;
  is $reader->files->map('path')->to_array, [map { $_->path } @members], 'same names';
  is $reader->files->[0]->asset->slurp,     'abc', 'same size in streaming parser';
};

subtest 'large binary sizes' => sub {
  my $size   = 10 * 1024**3 + 17;
  my $header = header('large', 0);
  substr $header, 124, 12, pack('CxxxQ>', 128, $size);
  substr $header, 148, 8,  ' ' x 8;
  substr $header, 148, 8,  sprintf("%06o\0 ", unpack('%32C*', $header));
  my $fh  = archive($header);
  my $pos = 512 + $size + (-$size % 512);
  defined sysseek($fh, $pos, SEEK_SET)            or die $!;
  syswrite($fh, header('last', 0) . $end) == 1536 or die $!;
  my @files;
  my $tar = Mojo::Tar->new;
  $tar->on(member => sub ($tar, $file) { push @files, $file });
  $tar->scan($fh);
  is $files[0]->size,          $size, 'GNU binary size';
  is $files[1]->header_offset, $pos,  '64-bit seek past 10 GiB';
};

subtest 'reject incomplete or inconsistent archives' => sub {
  my $tar = Mojo::Tar->new;
  like dies { $tar->scan(archive('x' x 512)) }, qr/checksum/, 'invalid checksum';
  like dies { $tar->scan(archive(header('large', 4096) . $end)) }, qr/Truncated/, 'truncated file';
  like dies { $tar->scan(archive(header('empty', 0) . ("\0" x 512))) }, qr/Truncated/,
    'one end block';
  like
    dies { $tar->scan(archive(header('PaxHeader', 10, 'x') . pack('a512', "10 size=3\n") . $end)) },
    qr/Orphan/, 'unapplied metadata';
  ok !$tar->is_complete, 'incomplete after failure';
  $tar->scan(archive(header('file', 0) . $end));
  ok $tar->is_complete, 'fresh metadata on next scan';
};

done_testing;
