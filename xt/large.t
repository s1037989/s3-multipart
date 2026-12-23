use Mojo::Base -strict, -signatures;
use Test::More;
use File::Temp qw(tempdir);
use Mojo::Tar;
use POSIX       ();
use Time::HiRes qw(sleep time);

my $dir  = tempdir(CLEANUP => 1);
my $log  = "$dir/requests";
my $tar  = "$dir/large.tar";
my $size = 2**31;
open my $out, '>:raw', $tar or die $!;
for my $name ('one', 'two') {
  print $out Mojo::Tar::File->new(type => 0, path => $name, size => $size)->to_header;
  seek($out, $size, 1) or die $!;
}
print $out "\0" x 1024;
close $out or die $!;

my $scheme = 'http';
if (my $tls = $ENV{TAR_TEST_TLS_DIR}) {
  $ENV{MOJO_CA_FILE} = "$tls/cert.pem";
  $scheme = 'https';
}
my $server_pid = open my $server, '-|', $^X, 't/server.pl', $log or die $!;
my $child;

END {
  if ($child) { kill 'TERM', $child; waitpid $child, 0 }
  if ($server_pid && $server_pid > 0) { kill 'TERM', $server_pid; close $server }
}
local $SIG{ALRM} = sub { die "Test timed out\n" };
alarm 600;
chomp(my $port = <$server>);
local @ENV{qw(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION)}
  = qw(test secret testtoken us-east-1);
my @cmd = (
  $^X, 'bin/s3-multipart', '--tar', '--endpoint', "$scheme://127.0.0.1:$port", '--concurrency', 2,
  '--part-mib', 64,        '--state-dir', "$dir/cache", $tar, 's3://testing/data/'
);
$child = fork;
die $! unless defined $child;
if (!$child) { exec @cmd or POSIX::_exit(126) }
my %seen;
open my $events, '<', $log or die $!;

while (!$seen{one} || !$seen{two}) {
  my $line = <$events>;
  if (!defined $line) {
    if (waitpid($child, POSIX::WNOHANG()) > 0) {
      undef $child;
      die "Uploader exited before both files reached part 2\n";
    }
    sleep 0.025;
    seek $events, 0, 1 or die $!;
    next;
  }
  $seen{$1} = 1 if $line =~ m{^PUT data/(one|two) 2 };
}
close $events;
kill 'INT', $child;
waitpid $child, 0;
my $status = $?;
undef $child;
is($status >> 8, 130, 'interrupted in progress');
is system(@cmd), 0, 'resumed';
my (%parts, %done);
open my $all, '<', $log or die $!;

while (my $line = <$all>) {
  $parts{$1}{$2}++ if $line =~ m{^PUT data/(one|two) (\d+) };
  $done{$1} = $2 if $line =~ m{^DONE data/(one|two) (\d+)};
}
for my $name ('one', 'two') {
  is $done{$name},                  $size, "$name completed 2 GiB";
  is scalar(keys %{$parts{$name}}), 32,    "$name sent 32 distinct parts";
  is $parts{$name}{1},              1,     "$name skipped part 1 on restart";
}
alarm 0;
done_testing;
