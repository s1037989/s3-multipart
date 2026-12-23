package TarToS3::Reader;
use Mojo::Base -base, -signatures;

use Digest::SHA;
use Fcntl qw(SEEK_SET);
use Mojo::IOLoop::Stream;
use Mojo::Promise;
use POSIX  ();
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use TarToS3::Index;

# One outstanding command per worker. The socket only carries a single bounded
# response at a time. Readers only perform local file operations and hashing.
sub spawn ($class, $inputs, $state, $siblings) {
  socketpair(my $parent, my $child, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!\n";
  my $pid = fork;
  die "fork: $!\n" unless defined $pid;
  if (!$pid) {
    close $parent;
    for my $other (@$siblings) {
      my $handle = $other->{stream}->handle;
      close $handle if $handle;
    }
    local $SIG{INT} = local $SIG{TERM} = 'DEFAULT';

    eval { _serve($child, $inputs, $state); 1 } or do { warn $@; POSIX::_exit(1) };
    POSIX::_exit(0);
  }
  close $child;
  $parent->blocking(0);
  my $self   = $class->new(pid => $pid);
  my $stream = $self->{stream} = Mojo::IOLoop::Stream->new($parent)->timeout(0);
  $stream->on(error => sub ($s, $err) { $self->{failure} = "Reader socket: $err" });
  $stream->on(
    close => sub ($s) {
      $self->{failure} //= 'Reader exited unexpectedly';
      if (my $p = delete $self->{pending}) { $p->reject($self->{failure}) }
    }
  );
  $stream->on(
    read => sub ($s, $bytes) {
      $self->{buffer} .= $bytes;
      return if length($self->{buffer}) < $self->{want};
      my $p = delete $self->{pending};
      $p->resolve(delete $self->{buffer});
    }
  );
  $stream->start;
  return $self;
}

sub ask_p ($self, $length, @args) {
  return Mojo::Promise->reject($self->{failure}) if $self->{failure};
  die "Concurrent worker commands\n"             if $self->{pending};
  $self->{want} = $length;
  my $promise = $self->{pending} = Mojo::Promise->new;
  $self->{stream}->write(join(' ', @args) . "\n");
  return $promise;
}

sub close ($self) {
  my $s = delete $self->{stream} or return;
  $s->close;
  $s->unsubscribe($_) for qw(read close error);
}

sub _write ($fh, $bytes) {
  my $off = 0;
  while ($off < length $bytes) {
    my $n = syswrite $fh, $bytes, length($bytes) - $off, $off;
    die "Write failed: $!\n" unless $n;
    $off += $n;
  }
}

sub _cache ($file) {
  my %cache;
  return \%cache unless -e $file;
  open my $fh, '<:raw', $file or die "Read checkpoint: $!\n";
  my $tail = '';
  while (1) {
    my $n = sysread $fh, my $block, 65536;
    die "Read checkpoint: $!\n" unless defined $n;
    last                        unless $n;
    $tail .= $block;
    while ($tail =~ s/\A([^\n]*)\n//) {
      my $line = $1;
      $cache{$1} = $2 if $line =~ /\A(\d+:\d+) ([0-9a-f]{64})\z/;
    }
    die "Invalid checkpoint\n" if length($tail) > 128;
  }
  return \%cache;
}

sub _serve ($socket, $inputs, $state) {
  my ($fh, $id);
  my ($commands, $source, $cache, $log) = ('', '');
  while (1) {
    my $n = sysread $socket, my $bytes, 1024;
    die "Read command: $!\n" unless defined $n;
    last                     unless $n;
    $commands .= $bytes;
    next unless $commands =~ s/\A([^\n]+)\n//;
    my ($cmd, $args) = split / /, $1, 2;
    if ($cmd eq 'open') {
      die "Invalid input\n" unless $args =~ /^\d+$/ && $inputs->[$args];
      my $path = $inputs->[$args]{path};
      $id = $inputs->[$args]{id};
      open $fh, '<:raw', $path or die "Open input: $!\n";
      $cmd = 'check';
    }
    die "Input changed. Restart with an immutable input.\n"
      unless TarToS3::Index::identity($fh) eq $id;
    if ($cmd eq 'check') { _write($socket, '1'); next }
    my ($pos, $size, $tag) = split / /, $args;
    die "Invalid disk range\n" unless $pos =~ /^\d+$/ && $size =~ /^\d+$/ && $pos + $size <= -s $fh;

    if ($cmd eq 'hash') {
      die "Invalid checkpoint key\n" unless $tag =~ /^[a-f0-9]{64}$/;
      if ($tag ne $source) {
        $source = $tag;
        $log    = "$state/$tag.parts";
        $cache  = _cache($log);
      }
      if (my $hex = $cache->{"$pos:$size"}) { _write($socket, $hex); next }
    }
    defined sysseek($fh, $pos, SEEK_SET) or die "Input seek: $!\n";
    my $sha  = $cmd eq 'hash' ? Digest::SHA->new(256) : undef;
    my $left = $size;
    while ($left) {
      my $read = sysread $fh, my $chunk, ($left < 131072 ? $left : 131072);
      die "Input read: $!\n"         unless defined $read;
      die "Unexpected EOF at $pos\n" unless $read;
      $left -= $read;
      if   ($sha) { $sha->add($chunk) }
      else        { _write($socket, $chunk) }
    }
    next                                 unless $sha;
    die "Input changed during hashing\n" unless TarToS3::Index::identity($fh) eq $id;
    my $hex = $cache->{"$pos:$size"} = $sha->hexdigest;
    open my $out, '>>:raw', $log or die "Write checkpoint: $!\n";
    _write($out, "\n$pos:$size $hex\n");
    CORE::close $out or die "Close checkpoint: $!\n";
    _write($socket, $hex);
  }
}

1;
