#!/usr/bin/env perl
# Perl 5.26+ and Mojolicious. Start the mock server on 127.0.0.1:3009 first.
use v5.26;
use Mojo::Base -strict, -signatures;
use List::Util qw(min);
use Mojo::Log;
use Mojo::Promise;
use Mojo::UserAgent;

my $log = Mojo::Log->new;
my $ua  = Mojo::UserAgent->new;
my $concurrency = shift // 5;
die "Usage: perl $0 [concurrency]\n" if @ARGV || $concurrency !~ /\A[1-9][0-9]*\z/;

my @members = map { sprintf 'file-%04d.bin', $_ } 1 .. 12;
my $body = 'x' x 65536;
my $count = scalar @members;
my $slots = min($concurrency, $count);
my @free  = 0 .. $slots - 1;
my (@rows, @errors);
my %counts = (uploaded => 0, skipped => 0, failed => 0, error => 0);
my $settled = 0;
my $live = -t STDERR && ($ENV{TERM} // '') ne 'dumb';
my $painted = 0;
my $fatal;

# Draw at stage transitions. A local HEAD/PUT/HEAD can finish between timer ticks.
my $batch = Mojo::Promise->map({concurrency => $concurrency}, \&upload_member_p, @members);
draw();
$batch->catch(sub ($err) {
  $fatal = "$err" =~ s/\s+$//r;
  return ();
})->wait;

draw() if defined $fatal;
if ($live) { print STDERR "\n" }
else       { print_result(summary()) }
$log->error($_) for @errors;
if (defined $fatal) {
  $log->fatal("FATAL: $fatal");
  exit 1;
}
$log->info(sprintf 'uploaded=%02d skipped=%02d failed=%02d error=%02d attempted=%02d',
  @counts{qw(uploaded skipped failed error)}, $settled);

sub upload_member_p ($name) {
  my $url  = "http://127.0.0.1:3009/objects/$name";
  my $slot = shift @free;
  my $row  = $rows[$slot] = {label => $name, percent => 0, stage => 'start'};
  draw() if $painted;

  return Mojo::Promise->resolve->then(sub {
    progress($row, 25, 'pre-check');
    return $ua->head_p($url);
  })->then(sub ($head) {
    my $code = $head->result->code;
    return 'skipped' if $code == 200;
    die "HEAD $name $code\n" unless $code == 404;

    progress($row, 50, 'upload');
    return $ua->put_p($url => $body);
  })->then(sub ($put) {
    return $put unless ref $put;
    my $res = $put->result;
    die "PUT $name " . $res->code . "\n" unless $res->is_success;

    progress($row, 75, 'post-check');
    return $ua->head_p($url);
  })->then(sub ($head) {
    return $head unless ref $head;
    my $code = $head->result->code;
    return 'uploaded' if $code == 200;
    # Keep the mock's distinction between a failed check and an exception.
    die "HEAD $name $code\n" unless $code == 404 || rand() < 0.20;
    return 'failed';
  })->then(sub ($result) {
    return finish($slot, $result);
  })->catch(sub ($err) {
    my $message = "$name ($row->{stage}): $err" =~ s/\s+$//r;
    finish($slot, 'error');
    die "$message\n" if $err =~ /connection refused/i;
    push @errors, $message;
    return 'error';
  });
}

sub progress ($row, $percent, $stage) {
  @$row{qw(percent stage)} = ($percent, $stage);
  draw();
}

sub finish ($slot, $result) {
  my $row = $rows[$slot];
  $row->{percent} = 100 if $result eq 'uploaded' || $result eq 'skipped';
  $row->{stage} = $result;
  $row->{settled} = 1;
  ++$counts{$result};
  ++$settled;
  push @free, $slot;
  draw();
  print_result($row) unless $live;
  return $result;
}

sub print_result ($row) {
  printf STDERR "%s %3d%% %s\n", @$row{qw(label percent stage)};
}

# Count every settled attempt once, even after its slot has been reused.
# Failed rows retain the percentage of the last stage reached.
sub summary () {
  my $sum = 100 * $settled;
  for my $row (@rows) {
    $sum += $row->{percent} unless $row->{settled};
  }
  my $stage = $settled == $count ? 'done' : 'running';
  $stage = 'FAIL' if $counts{failed} || $counts{error};
  $stage = 'aborted' if defined $fatal;
  return {label => "Total $settled/$count", percent => int($sum / $count), stage => $stage};
}

sub draw () {
  return unless $live;
  my ($cols, $lines) = terminal_size();
  if ($lines < $slots + 1 || $cols < 36) {
    print STDERR "\n" if $painted;
    $live = 0;
    return;
  }

  # Leave the cursor on the total row. Reserve one column to avoid auto-wrap.
  my $size = min(50, $cols - 33);
  my $frame = $painted ? "\r\e[" . $slots . 'A' : '';
  for my $row (@rows) {
    $frame .= "\r" . format_row($row, $size) . "\e[K\r\n";
  }
  $frame .= "\r" . format_row(summary(), $size) . "\e[K";
  print STDERR $frame;
  $painted = 1;
}

sub format_row ($row, $size) {
  my $filled = int($size * $row->{percent} / 100);
  my $bar = '#' x $filled . '-' x ($size - $filled);
  return sprintf '%-13s [%s] %3d%% %-10s', $row->{label}, $bar, $row->{percent}, $row->{stage};
}

sub terminal_size () {
  state $request = eval { require 'sys/ioctl.ph'; TIOCGWINSZ() };
  my $size = pack 'S4', 0, 0, 0, 0;
  if (defined $request && ioctl(STDERR, $request, $size)) {
    my ($lines, $cols) = unpack 'S2', $size;
    return ($cols, $lines) if $cols && $lines;
  }
  return ($ENV{COLUMNS} || 80, $ENV{LINES} || 24);
}
