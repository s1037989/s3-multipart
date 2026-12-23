use Mojo::Base -strict, -signatures;
use File::Temp qw(tempdir);
use Test::More;
use POSIX ();

my $dir    = tempdir(CLEANUP => 1);
my $log    = "$dir/log";
my $scheme = 'http';
if (my $tls = $ENV{TAR_TEST_TLS_DIR}) {
  $scheme = 'https';
  $ENV{MOJO_CA_FILE} = "$tls/cert.pem";
}
my $pid = open my $server, '-|', $^X, 't/server.pl', $log or die $!;

END {
  if ($pid && $pid > 0) { kill 'TERM', $pid; close $server }
}
alarm 90;
chomp(my $port = <$server>);
local @ENV{qw(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION)}
  = qw(test secret testtoken us-east-1);

my @files = ("$dir/resume +%#", "$dir/resume +%#.extra", "$dir/small");
for my $i (0 .. 2) {
  open my $fh, '>:raw', $files[$i] or die $!;
  if (!$i) {
    print $fh 'b' x 65536 for 1 .. 160;
  }
  print $fh "tail$i";
  close $fh or die $!;
}

sub run_client ($state, @names) {
  my $child = open my $pipe, '-|';
  die $! unless defined $child;
  if (!$child) {
    open STDERR, '>&', \*STDOUT or POSIX::_exit(125);
    exec $^X, 'bin/s3-multipart', '--endpoint', "$scheme://127.0.0.1:$port", '--part-mib', 5,
      '--state-dir', "$dir/$state", @names, 's3://testing/import/'
      or POSIX::_exit(126);
  }
  my $output = '';
  $output .= $_ while <$pipe>;
  close $pipe;
  return ($? >> 8, $output);
}

my ($rc, $text) = run_client('first', @files);
is $rc, 1, 'one file interrupted' or diag $text;
like $text, qr/InjectedFailure/, 'interrupted after two parts';
is scalar(() = $text =~ /complete import/g), 2, 'two other files completed';
($rc, $text) = run_client('newcache', @files);
is $rc, 0, 'resumed with an empty cache' or diag $text;
like $text, qr/2 parts reused/, 'two SHA-256 matches';
is scalar(() = $text =~ /skipped import/g), 2, 'other completed files skipped';
($rc, $text) = run_client('newcache', @files);
is $rc,                                     0, 'third run successful';
is scalar(() = $text =~ /skipped import/g), 3, 'three existing files skipped';
($rc, $text) = run_client('newcache', $files[0], $files[0]);
ok $rc && $text =~ /Duplicate key/, 'duplicate basename refused';
my ($active, $count) = (-1, 0);
open my $events, '<', $log or die $!;

while (<$events>) {
  $active = $1 if /^ACTIVE (\d+)/;
  $count++     if m{^PUT import/resume%20%2B%25%23 [12] };
}
is $count,  2, 'each saved part sent once';
is $active, 0, 'completion leaves no outstanding multipart uploads';
alarm 0;
done_testing;
