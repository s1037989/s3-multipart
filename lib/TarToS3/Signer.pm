package TarToS3::Signer;
use Mojo::UserAgent;
use Mojo::Base Mojo::UserAgent->with_roles('+AWSSignature4'), -signatures;
use Time::Piece ();

# The awssig4 generator constructs a signer of this class for each request.
# Supply the hash of the exact byte range instead of calling req->body on a stream.
has 'hashed_payload';
has time => sub { Time::Piece::gmtime() };

sub header_list ($self) {
  my $headers = $self->_tx->req->headers->to_hash;
  return [sort { lc($a) cmp lc($b) }
    grep {/^(?:host$|x-amz-|content-type$|if-none-match$)/i} keys %$headers];
}

sub authorization ($self) {
  my $req = $self->_tx->req;
  $req->headers->host($req->url->host_port);
  return $self->SUPER::authorization;
}

# Let the role generate Authorization. Attach the already hashed payload
# before the nonblocking user agent starts the request.
sub build_tx ($self, $method, $url, $headers, $generator, $config, $prepare) {
  my $tx = $self->SUPER::build_tx($method, $url, $headers, $generator, $config);
  $prepare->($tx);
  return $tx;
}

1;
