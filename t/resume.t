use Mojo::Base -strict, -signatures;
use Test::More;
use Mojo::Message::Response;
use Mojo::DOM;
use Digest::SHA qw(sha256_hex);
use Mojo::Util  qw(b64_encode);
use TarToS3::Upload;
use TarToS3::Progress;

{

  package FakeReader;
  use Mojo::Base -base, -signatures;

  sub ask_p ($self, $length, $op, $pos = 0, @rest) {
    return Mojo::Promise->resolve(1) if $op eq 'check';
    return Mojo::Promise->resolve(Digest::SHA::sha256_hex("$pos"));
  }
}
{

  package FakeS3;
  use Mojo::Base -base, -signatures;
  has [qw(ids stored)];
  has sent => sub { [] };
  sub uploads_p ($self, @) { Mojo::Promise->resolve($self->ids) }
  sub parts_p   ($self, @) { Mojo::Promise->resolve($self->stored) }

  sub request_p ($self, $r) {
    return Mojo::Promise->resolve(undef) if $r->{method} eq 'HEAD';
    if ($r->{method} eq 'PUT') {
      push @{$self->sent}, [$r->{query}{partNumber}, $r->{part}{pos}, $r->{part}{size}];
      my $rtn = Mojo::Message::Response->new;
      $rtn->headers->etag('"tag"')
        ->header('x-amz-checksum-sha256' => $r->{headers}{'X-Amz-Checksum-Sha256'});
      return Mojo::Promise->resolve($rtn);
    }
    $self->{xml} = $r->{body};
    return Mojo::Promise->resolve(
      Mojo::DOM->new->xml(1)->parse('<Result><ETag>ok</ETag></Result>'));
  }
}

sub scenario ($ids, $parts) {
  my $s3  = FakeS3->new(ids => $ids, stored => $parts);
  my $e   = {header => 0, offset => 512, size => 13, key => 'target', source => 'test'};
  my $app = TarToS3::Upload->new(s3 => $s3, part_bytes => 5,
    progress => TarToS3::Progress->new(live => 0));
  my $failed;
  local *STDERR;
  open STDERR, ">", \my $output or die $!;
  $app->run_p([$e], [FakeReader->new])->then(sub ($n) {
    $failed = $n;
  })->wait;
  return ($failed, $s3, $e);
}

sub stored ($pos, $length) {
  return {
    sha  => b64_encode(pack('H*', sha256_hex("$pos")), ''),
    size => $length,
    etag => '"value"'
  };
}
subtest 'resume hole' => sub {
  my ($failed, $s3, $e) = scenario(['abc'], {1 => stored(512, 5), 3 => stored(522, 3)});
  is $failed, 0, 'success';
  is_deeply $s3->sent, [[2, 517, 5]], 'only missing part between saved parts';
  is $e->{reused}, 2, 'both remote parts reused';
  my @numbers = $s3->{xml} =~ m{<PartNumber>(\d+)</PartNumber>}g;
  is_deeply \@numbers, [1, 2, 3], 'ordered completion';
};
subtest 'repair short and corrupt parts' => sub {
  my ($failed, $s3, $e)
    = scenario(['abc'], {1 => stored(512, 4), 2 => stored(517, 5), 3 => stored(521, 3)});
  is $failed, 0, 'success';
  is_deeply $s3->sent, [[1, 512, 5], [3, 522, 3]],
    'replace short first and wrong-digest final parts';
  is $e->{reused}, 1, 'intact middle part reused';
};
for my $case ([['a', 'b'], {}, qr/Multiple active/], [['a'], {4 => stored(527, 1)}, qr/beyond end/])
{
  my ($failed, $s3, $e) = scenario(@$case[0, 1]);
  is $failed, 1, 'failed member counted';
  like $e->{error}, $case->[2], 'conflict explained';
  is_deeply $s3->sent, [], 'no data sent';
  ok !$s3->{xml}, 'no completion';
}
done_testing;
