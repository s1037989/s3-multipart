#!/usr/bin/env perl
# Perl 5.26+, Mojolicious 9.55. Run with an optional job count, e.g. 40.
use v5.26;
use Mojo::Base -strict, -signatures;
use Mojo::IOLoop;
use Mojo::Promise;
use List::Util qw(max min);

my $count = shift // 15;
die "Usage: $0 [positive-job-count]\n" if @ARGV || $count !~ /\A[1-9][0-9]*\z/;
my @jobs = map { sprintf 'Job %02d', $_ } 1 .. $count;

my @errors = run_jobs(15, \@jobs, \&work_p);
print STDERR "$_\n" for @errors;
exit(@errors ? 1 : 0);

# Replace this demo with a nonblocking operation. Report cumulative work
# as often as needed and return a promise that settles when the job ends.
sub work_p ($job, $progress) {
  my $promise = Mojo::Promise->new;
  my $done    = 0;
  my $total   = 60 + int rand 120;
  my $timer;
  $timer = Mojo::IOLoop->recurring(0.04 => sub ($loop) {
    $progress->(++$done, $total);
    return if $done < $total;
    $loop->remove($timer);
    $promise->resolve($job);
  });
  return $promise;
}

# Standalone CLI boundary. Wait for every job, then return any errors.
sub run_jobs ($limit, $jobs, $worker) {
  return () unless @$jobs;
  die "Concurrency must be positive\n" unless $limit > 0;
  my $count   = scalar @$jobs;
  my $slots   = min($limit, $count);
  my @free    = 0 .. $slots - 1;
  my $settled = 0;
  my (@rows, @errors);
  my $live = -t STDERR && ($ENV{TERM} // '') ne 'dumb';
  my $painted = 0;

  # Each job has equal weight. Settled jobs include failures and keep their
  # credit after their slots are reused. Queued jobs contribute zero.
  my $summary = sub {
    my $sum = 100 * $settled;
    for my $row (@rows) {
      $sum += $row->{percent} if $row->{status} eq 'run';
    }
    my $percent = $settled == $count ? 100 : min(99, int($sum / $count));
    my $status  = @errors ? 'FAIL' : $settled == $count ? 'done' : 'run';
    return {label => "Total $settled/$count", short => 'Total', percent => $percent, status => $status};
  };

  my $draw = sub {
    return unless $live;
    my ($cols, $lines) = terminal_size();
    if ($lines < $slots + 1 || $cols < 28) {
      print STDERR "\n" if $painted;
      $live = 0;
      return;
    }
    # Park the cursor on the total so 15 workers fit in exactly 16 lines.
    my $frame = $painted ? "\r\e[" . $slots . 'A' : '';
    for my $row (@rows) {
      $frame .= "\r" . format_row($row, $cols - 1) . "\e[K\r\n";
    }
    $frame .= "\r" . format_row($summary->(), $cols - 1) . "\e[K";
    print STDERR $frame;
    $painted = 1;
  };

  my $start = sub ($job) {
    my $slot = shift @free;
    my $label = "$job";
    $label =~ s/[^\x20-\x7e]/?/g;  # One printable column per character
    my $row = $rows[$slot] = {label => $label, percent => 0, status => 'run'};
    my $progress = sub ($done, $total) {
      return unless defined $total && $total > 0;
      $row->{percent} = max(0, min(100, int(100 * $done / $total)));
    };

    # Start inside then() so a synchronous exception also becomes a rejection.
    return Mojo::Promise->resolve->then(sub {
      return $worker->($job, $progress);
    })->then(sub (@results) {
      ++$settled;
      $row->{percent} = 100;
      $row->{status}  = 'done';
      return ();
    })->catch(sub (@reasons) {
      ++$settled;
      $row->{status} = 'FAIL';
      push @errors, "$label failed: " . ($reasons[0] // 'unknown error');
      return ();  # Keep mapping queued jobs. Report failures after the last draw.
    })->finally(sub {
      push @free, $slot;
      printf STDERR "%s %3d%% %s\n", $label, $row->{percent}, $row->{status} unless $live;
      return ();
    });
  };

  my $batch = Mojo::Promise->map({concurrency => $limit}, $start, @$jobs);
  $draw->();
  my $refresh = $live ? Mojo::IOLoop->recurring(0.1 => $draw) : undef;
  $batch->catch(sub ($error, @rest) {
    push @errors, "Batch failed: $error";
    return ();
  })->wait;
  Mojo::IOLoop->remove($refresh) if defined $refresh;
  $draw->();
  unless ($live) {
    my $total = $summary->();
    printf STDERR "%s %3d%% %s", @$total{qw(label percent status)};
  }
  print STDERR "\n";
  return @errors;
}

sub format_row ($row, $width) {
  my $label_width = min(16, int($width / 3));
  my $label = $row->{label};
  $label = $row->{short} if $row->{short} && length($label) > $label_width;
  my $size = min(50, $width - $label_width - 13);
  my $filled = int($size * $row->{percent} / 100);
  my $bar = '#' x $filled . '-' x ($size - $filled);
  return sprintf '%-*.*s [%s] %3d%% %-4s',
    $label_width, $label_width, $label, $bar, $row->{percent}, $row->{status};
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
