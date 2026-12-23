use Mojo::Base -strict, -signatures;
use Test::More;
use TarToS3::Index;
use File::Temp qw(tempdir);
use Encode 'encode';

my $dir = tempdir(CLEANUP => 1);
my $tar = "$dir/archive.tar";
my $end = "\0" x 1024;

sub item ($type, $name, $body = '') {
  return
      Mojo::Tar::File->new(type => $type, path => $name, size => length($body))->to_header
    . $body
    . ("\0" x (-length($body) % 512));
}

sub scan ($bytes) {
  open my $fh, '>:raw', $tar or die $!;
  print $fh $bytes or die $!;
  close $fh        or die $!;
  my @rows;
  TarToS3::Index::scan($tar, 'set/', sub ($entry) { push @rows, $entry });
  return @rows;
}
my $gnu    = 'segment/' x 80 . 'file λ';
my $pax    = 'a' x 125 . '+=%.bin';
my $record = '142 path=' . $pax . "\n";
is length($record), 142, 'pax byte length';
my $archive
  = item('5', 'dir')
  . item('L', 'long',   encode('UTF-8', "$gnu\0"))
  . item(0,   'one',    'a' x 513)
  . item('x', 'header', $record)
  . item(0,   'two',    'abc')
  . item('2', 'link')
  . item(0,   'empty')
  . $end;
my @rows = scan($archive);
is scalar(@rows), 5, 'indexes files and non-files';
ok !exists($rows[0]{key}) && !exists($rows[3]{key}), 'no link or directory upload';
is $rows[1]{key},                         "set/$gnu", 'multi-block GNU record';
is $rows[2]{key},                         "set/$pax", 'pax record';
is $rows[4]{size},                        0,          'empty member';
is substr($archive, $rows[2]{offset}, 3), 'abc',      'data offset follows padded odd-sized file';
is $rows[1]{header} + 512,                $rows[1]{offset}, 'header offset';

for my $case (
  [item(0, '../bad') . $end,             qr/Unsafe/],
  [item(0, '/bad') . $end,               qr/Unsafe/],
  [item(0, 'a') . item(0, './a') . $end, qr/Duplicate/],
  ['x' x 512,                            qr/checksum/],
  [item(0, 'hi', 'payload'),             qr/Truncated/],
  [item('S', 'sparse') . $end,           qr/Unsupported/]
  )
{
  eval { scan($case->[0]) };
  like $@, $case->[1], 'reject invalid archive or unsafe key';
}

my @files = scan(item(7, './contiguous', 'ok') . $end);
is $files[0]{key}, 'set/contiguous', 'file selection and key mapping';
open my $fh, '<:raw', $tar or die $!;
my $id = TarToS3::Index::identity($fh);
is $files[0]{source}, Digest::SHA::sha256_hex("$id:$files[0]{offset}:2"),
  'restart marker unchanged';
done_testing;
