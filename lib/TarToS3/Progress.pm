package TarToS3::Progress;
use Mojo::Base -base, -signatures;
use Mojo::IOLoop;
use Mojo::Util qw(steady_time);

has live   => sub { -t STDERR && ($ENV{TERM} // '') ne 'dumb' };
has active => sub { +{} };

sub start ($self) {
  my ($rows, $cols) = (24, 80);
  if ($self->live) {
    my $buf = "\0" x 8;
    ($rows, $cols) = unpack 'SS', $buf if $^O eq 'linux' && ioctl(STDERR, 0x5413, $buf);
    $self->{rows} = ($rows || 24) - 2;
    $self->{cols} = ($cols || 80) - 1;
  }
  $self->{last}  = steady_time;
  $self->{max}   = 0;
  $self->{timer} = Mojo::IOLoop->recurring(
    0.2 => sub ($loop) {
      my $now = steady_time;
      my $gap = $now - $self->{last};
      $self->{max}  = $gap if $gap > $self->{max};
      $self->{last} = $now;
      $self->_draw if $self->live;
    }
  );
}

sub begin ($self, $e) {
  $e->{status}                  = 'checking';
  $e->{confirmed}               = $e->{current} = $e->{reused} = 0;
  $self->active->{$e->{header}} = $e;
}

sub _line ($self, $e, $live) {
  my $done = $e->{confirmed} + $e->{current};
  my $frac = $e->{size} ? $done / $e->{size} : ($e->{status} =~ /^(complete|skipped)$/ ? 1 : 0);
  my $bars = int($frac * 12);
  my $name = $e->{key};
  $name =~ s/([^\x20-\x7e])/sprintf("\\x{%x}",ord $1)/ge if $live;
  my $text = sprintf "[%s%s] %3d%% %s %s", '=' x $bars, ' ' x (12 - $bars), int(100 * $frac),
    $e->{status}, $name;
  if (!$live) {
    $text .= " ($done/$e->{size} bytes, $e->{reused} parts reused)";
    if (my $err = $e->{error}) { $err =~ s/[\x00-\x1f\x7f]+/ /g; $text .= "  $err" }
  }
  if ($live && length($text) > $self->{cols} && $self->{cols} > 42) {
    $text = substr($text, 0, 35) . '...' . substr($text, 38 - $self->{cols});
  }
  return $live ? substr($text, 0, $self->{cols}) : $text;
}

sub _clear ($self) {
  my $n = delete $self->{shown} or return;
  print STDERR "\e[", $n, "A\r\e[J";
}

sub _draw ($self) {
  $self->_clear;
  my @ids = sort { $a <=> $b } keys %{$self->active};
  splice @ids, $self->{rows} if $self->{rows} > 0 && @ids > $self->{rows};
  $self->{shown} = scalar @ids;
  print STDERR join '', map { $self->_line($self->active->{$_}, 1) . "\n" } @ids;
}

sub finish ($self, $e) {
  delete $self->active->{$e->{header}};
  $self->_clear;
  print STDERR $self->_line($e, 0), "\n";
}

sub stop ($self) {
  return unless $self->{timer};
  Mojo::IOLoop->remove(delete $self->{timer});
  $self->_clear;
  printf STDERR "Longest 200 ms timer interval %.3fs\n", $self->{max} if $self->{max};
}
1;
