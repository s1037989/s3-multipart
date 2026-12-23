requires 'perl', '5.026';
requires 'Mojolicious', '9.54';
# Mojo::Tar with the scan API is provided in vendor/Mojo-Tar-scan.
requires 'Mojo::UserAgent::Role::AWSSignature4', '0.01';
requires 'Role::Tiny', '2.002';
requires 'Class::Method::Modifiers', '2.12';
requires 'IO::Socket::SSL', '2.009';
requires 'Net::SSLeay';
on test => sub {
  requires 'Test::More';
};
