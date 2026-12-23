use Mojo::Base -strict, -signatures;
use Test2::V0;

use Mojo::File qw(path);
use Mojo::Tar;

my $example = path(qw(t example.tar));
plan skip_all => 'Cannot open t/example.tar' unless -r "$example";

subtest 'constants' => sub {
  is Mojo::Tar::TAR_USTAR_PADDING_POS, 500, 'TAR_USTAR_PADDING_POS';
  is Mojo::Tar::TAR_USTAR_PADDING_LEN, 12,  'TAR_USTAR_PADDING_LEN';
};

subtest 'looks_like_tar' => sub {
  my $tar = Mojo::Tar->new;
  is $tar->looks_like_tar(''),                              0, 'short';
  is $tar->looks_like_tar('1' x Mojo::Tar->TAR_BLOCK_SIZE), 0, 'pad missing';

  my $header = Mojo::Tar::File->new->to_header;
  is $tar->looks_like_tar($header), 1, 'looks like tar';

  substr $header, 0, 3, 'xxx';
  is $tar->looks_like_tar($header), 0, 'invalid checksum';
};

subtest 'extract' => sub {
  my $tar = Mojo::Tar->new;
  my $n   = $tar->files->size;
  ok !$tar->is_complete, 'not complete';

  my $files = Mojo::Collection->new;
  $tar->on(extracted => sub ($tar, $file) { push @$files, $file });

  my $fh = $example->open('<');
  while (1) {
    sysread $fh, my ($chunk), int(448 + rand 128) or last;
    $tar->extract($chunk);
  }

  is $files->size,                  11, 'extracted all files';
  is $files->map('type')->to_array, [0,    0,  5, 5, 5, 5, 5, 5, 5, 0,  0],   'type';
  is $files->map('size')->to_array, [1427, 86, 0, 0, 0, 0, 0, 0, 0, 23, 409], 'size';
  ok $tar->is_complete, 'is complete';

  my $file = $files->first;
  is $file->path,                 'Makefile.PL', 'file path';
  isnt $file->asset->path,        $file->path,   'asset is a temp file';
  is length($file->asset->slurp), $file->size,   'extracted file has matching file size';

  $file = $files->grep(sub { $_->path =~ /\.txt$/ })->first;
  is $file->path,
    't/some/example/path/with/a/long/file/3ttakojrzqwvbamb00jfzjh9xur071ht2cqbsbw63bprfw69xnj4sqfqoyyyrsnip9re0y1foxsa7jc0yzyinvjngzg5udea.txt',
    'file path with prefix';

  is +Mojo::Tar::File->new->from_header($file->to_header)->path, $file->path,
    'to_header() with prefix';

  is $tar->files->size, $n + 11, 'files was modified';
};

subtest 'create' => sub {
  my $tar = Mojo::Tar->new;
  ok !$tar->is_complete, 'not complete';

  my @files;
  $tar->on(adding => sub ($tar, $file) { push @files, $file });
  $tar->on(added => sub ($tar, $file) { is $file, exact_ref($files[-1]), 'added' });

  my $cb = $tar->files(Mojo::File->new->child('t')->list->map('to_rel'))->create;
  my $n  = $tar->files->size;
  is ref($cb), 'CODE', 'got a callback from create()';

  my $content = '';
  while (length(my $chunk = $cb->())) {
    $content .= $chunk;
  }

  ok $tar->is_complete, 'is complete';
  is substr($content, -512 * 2), Mojo::Tar->TAR_BLOCK_PAD x 2, 'padded at the end';

  my $files_size = $tar->files->reduce(sub { $b->asset->stat->size + $a }, 0);
  ok $files_size < length($content), "tar size > $files_size";

  my $file = $tar->files->grep(sub { $_->path =~ /tar\.t$/ })->first;
  like $file->path,  qr{tar\.t$}, 'file path';
  like $file->group, qr{\w},      'file group';
  like $file->owner, qr{\w},      'file owner';
  is $file->size, -s __FILE__, 'file size';
  is $file->type, 0,           'file type';
  is $file->uid,  $<,          'file uid';
  ok $file->gid > 0,            'file gid';
  ok $file->mode >= 0600,       'file mode';
  ok $file->mtime > 1000000000, 'file mtime';

  is $tar->files->size, $n, 'files was not modified';
};

sub _entry ($type, $name, $data = '') {
  my $file = Mojo::Tar::File->new(type => $type, path => $name, size => length $data);
  return $file->to_header . $data . ("\0" x ((-length $data) % 512));
}

sub _pax ($key, $value) {
  my $body = " $key=$value\n";
  my $size = length($body) + 1;
  $size++ while $size < length($body) + length($size);
  return "$size$body";
}

subtest 'Long member names' => sub {
  my $name    = ('segment/' x 70) . ('a' x 101) . "=\n\xc3\xa9";
  my $link    = 'b' x 120;
  my $short   = 's' x 100;
  my $pad     = Mojo::Tar->TAR_BLOCK_PAD x 2;
  my $gnu     = _entry('L', '././@LongLink', "$name\0") . _entry('K', '././@LongLink', "$link\0");
  my $records = _pax(mtime => '123.4') . _pax(path => $name) . _pax(linkpath => $link);
  my $pax     = _entry('x', 'PaxHeader', $records);

  for my $ext ($gnu, $pax) {
    my $bytes = $ext . _entry(2, 'truncated') . _entry(0, $short, "data\0") . $pad;
    my $tar   = Mojo::Tar->new;
    my (@start, @end);
    $tar->on(extracting => sub ($tar, $file) { push @start, $file->path });
    $tar->on(extracted  => sub ($tar, $file) { push @end,   $file->path });
    $tar->extract(substr $bytes, 0, 37, '') while length $bytes;

    ok $tar->is_complete, 'finished the archive';
    is \@start,                            [$name, $short], 'extracting sees resolved paths';
    is \@end,                              [$name, $short], 'extracted sees only real members';
    is $tar->files->map('path')->to_array, [$name, $short], 'names in files';
    is $tar->files->first->symlink,        $link,           'long link target';
    is $tar->files->[1]->symlink,          '',              'link target applies once';
    is $tar->files->[1]->asset->slurp,     "data\0",        'next member aligned';
  }

  my $path = 'f' x 101;
  my $bytes
    = _entry('L', '././@LongLink', $path)
    . _entry(0,   'truncated',     'first')
    . _entry('x', 'PaxHeader',     _pax(path => "$path.txt"))
    . _entry(0,   'truncated',     'second')
    . _entry(0,   'empty')
    . $pad;
  my $tar = Mojo::Tar->new->extract($bytes);
  is $tar->files->map('path')->to_array, [$path, "$path.txt", 'empty'], 'consecutive long names';
  is $tar->files->[0]->asset->slurp,     'first',                       'GNU file content';
  is $tar->files->[1]->asset->slurp,     'second',                      'pax file content';
};

subtest 'Global and local pax paths' => sub {
  my $global = 'g' x 110;
  my $pad    = Mojo::Tar->TAR_BLOCK_PAD x 2;
  my $tar    = Mojo::Tar->new;
  $tar->extract(_entry('g', 'GlobalHead', _pax(path => $global)));
  $tar->extract(_entry('x', 'PaxHeader',  _pax(path => 'local')) . _entry(0, 'first'));
  $tar->extract(_entry(0,   'second') . $pad);
  $tar->extract(_entry(0,   'third') . $pad);
  is $tar->files->map('path')->to_array, ['local', $global, 'third'], 'overrides and archive end';
};

subtest 'Invalid extended headers' => sub {
  for my $data ("0 path=x\n", "99 path=x\n", "9 path=xx", _pax(path => "a\0b")) {
    like dies { Mojo::Tar->new->extract(_entry('x', 'PaxHeader', $data)) }, qr/Invalid pax record/,
      'malformed record rejected';
  }
  my $header = Mojo::Tar::File->new(path => 'PaxHeader', type => 'x', size => 16777217)->to_header;
  like dies { Mojo::Tar->new->extract($header) }, qr/exceeds 16 MiB/, 'bound metadata buffering';
};

done_testing;
