use Mojo::Base -strict, -signatures;
use Test::More;
use Mojo::Tar;
use File::Temp  qw(tempdir);
use Digest::SHA qw(sha256_hex);
use POSIX       ();

my $dir    = tempdir(CLEANUP => 1);
my $tar    = "$dir/archive.tar";
my $log    = "$dir/requests";
my $scheme = 'http';
if ($ENV{TAR_TEST_TLS_DIR}) {
  $scheme = 'https';
  $ENV{MOJO_CA_FILE} = "$ENV{TAR_TEST_TLS_DIR}/cert.pem";
}
my $pid = open my $server, '-|', $^X, 't/server.pl', $log or die $!;

END {
  if ($pid && $pid > 0) { kill 'TERM', $pid; close $server }
}
local $SIG{ALRM} = sub { die "Upload test timed out\n" };
alarm 120;
my $port = <$server>;
chomp $port;
like $port, qr/^\d+$/, 'loopback simulator ready';
local @ENV{qw(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION)}
  = qw(test secret testtoken us-east-1);

open my $out, '>:raw', $tar or die $!;

sub member ($key, $size, $char = 'A') {
  print $out Mojo::Tar::File->new(type => 0, path => $key, size => $size)->to_header;
  my $left = $size;
  while ($left) {
    my $chunk = $left < 65536 ? $left : 65536;
    print $out $char x $chunk;
    $left -= $chunk;
  }
  print $out "\0" x (-$size % 512);
}
my $part = 5 * 1024**2;
print $out Mojo::Tar::File->new(type => 0, path => 'resume', size => 2 * $part + 3)->to_header;
for my $byte ('X', 'Y') { print $out $byte x 65536 for 1 .. 80 }
print $out 'end', "\0" x 509;
member('empty',    0);
member('retry',    333, 'R');
member('embedded', 41,  'B');
member('p/a +%#',  7,   'C');
print $out "\0" x 1024;
close $out or die $!;

sub upload ($prefix = 'example', $n = 3, @flags) {
  my $child = open my $pipe, '-|';
  die $! unless defined $child;
  if (!$child) {
    open STDERR, '>&', \*STDOUT or POSIX::_exit(125);
    exec $^X, 'bin/s3-multipart', '--tar', '--endpoint', "$scheme://127.0.0.1:$port",
      '--concurrency', $n, '--part-mib', 5, '--state-dir', "$dir/cache", @flags, $tar,
      "s3://testing/$prefix/"
      or POSIX::_exit(126);
  }
  my @lines;
  push @lines, $_ while <$pipe>;
  close $pipe;
  return ($? >> 8, join('', @lines));
}

my ($first, $errors) = upload();
is $first, 1, 'reports member failure' or diag $errors;
like $errors, qr/InjectedFailure/,             'part error exposed';
like $errors, qr/HTTP 200 InternalError/,      'embedded completion error exposed';
like $errors, qr/complete example\/retry/,     'transient HTTP 503 retried';
like $errors, qr/complete example\/empty/,     'empty file used its own multipart upload';
like $errors, qr/complete example\/p\/a \+%#/, 'special key';
my ($second, $resumed) = upload();
is $second, 0, 'restart succeeded' or diag $resumed;
like $resumed, qr/complete example\/resume .*2 parts reused/,   'paginated parts reused';
like $resumed, qr/complete example\/embedded .*1 parts reused/, 'retried completion only';
my ($third, $skipped) = upload();
is $third,                                      0, 'idempotent rerun';
is scalar(() = $skipped =~ /skipped example/g), 5, 'all objects skipped';
open my $in, '<', $log or die $!;
my (%seen, %done);

while (my $line = <$in>) {
  unlike $line, qr/VERIFY ERROR/, 'signature verified' if $line =~ /VERIFY ERROR/;
  push @{$seen{"$1:$2"}}, $3 if $line =~ /^PUT example\/(\S+) (\d+) (\w+)/;
  $done{$1} = $2 if $line =~ /^DONE example\/(\S+) (\d+)/;
}
is scalar(keys %done),          5,             'all members complete independently';
is $done{resume},               2 * $part + 3, 'exact byte count without padding';
is $done{empty},                0,             'empty object completed';
is $done{'p/a%20%2B%25%23'},    7,             'key encoding on wire';
is scalar @{$seen{'resume:1'}}, 1,             'first part sent once';
is scalar @{$seen{'resume:2'}}, 1,             'second part sent once';
is_deeply $seen{'resume:3'}, [(sha256_hex('end')) x 2],     'seek to final three bytes on restart';
is_deeply $seen{'retry:1'},  [(sha256_hex('R' x 333)) x 2], 'retry identical bytes';
is scalar @{$seen{'embedded:1'}}, 1, 'completion retry sent no data';

# Start five jobs and hold one HEAD open while other jobs finish. Exercise
# transport, transient and permission failures, including jobs after slot five.
$tar = "$dir/worker.tar";
open $out, '>:raw', $tar or die $!;
my @keys = ('slow', 'fast', 'another', 'third', 'fourth', 'denied', 'drop', 'transient', 'final');
member($_, 17) for @keys;
print $out "\0" x 1024;
close $out or die $!;
my ($rc, $trace) = upload('batch', 5, '--trace-head');
is $rc, 1, 'denied member reported' or diag $trace;
like $trace, qr/HEAD batch\/denied HTTP 403 \(request test-denied\)/, 'HTTP error with request ID';
like $trace, qr/HEAD batch\/drop failed: Transport:/,     'missing HTTP response reported';
like $trace, qr/HEAD batch\/drop attempt 2 started/,      'transport failure retried';
like $trace, qr/HEAD batch\/transient HTTP 503/,          '503 exposed';
like $trace, qr/HEAD batch\/transient attempt 2 started/, '503 retried';
is scalar(() = $trace =~ /complete batch\//g), 8, 'all other members finished';
like $trace, qr/complete batch\/final /, 'last member ran after errors';
unlike $trace, qr/testtoken|Credential=|secret|Signature=/,
  'trace excludes authorization and token';
my ($gap) = $trace =~ /timer interval ([0-9.]+)s/;
ok defined($gap) && $gap < 1.1, 'main loop ticked during a 1.2 s delayed HEAD' or diag $trace;
note "Longest 200 ms timer interval during delayed HEAD: ${gap}s";
my ($rerun, $again) = upload('batch', 1, '--trace-head');
is $rerun,                                    1, 'one denied member on serial run';
is scalar(() = $again =~ /skipped batch\//g), 8, 'eight existing objects skipped serially';
like $again, qr/HEAD batch\/final HTTP 200/, 'last HEAD after a serial failure';
my ($released, $early_put, $forbidden, $puts) = (0, 0, 0, 0);
open my $events, '<', $log or die $!;

while (my $line = <$events>) {
  $released++  if $line =~ m{^RELEASE batch/slow};
  $forbidden++ if $line =~ m{^(?:POST|PUT) batch/denied };
  next unless $line =~ m{^PUT batch/};
  $puts++;
  $early_put++ unless $released;
}
is $released, 1, 'one slow HEAD';
ok $early_put, 'a PUT reached the server before the slow HEAD returned';
is $forbidden, 0, 'no initiation or PUT for a 403';
is $puts,      8, 'one PUT for each missing object, none for existing objects';
alarm 0;
done_testing;
