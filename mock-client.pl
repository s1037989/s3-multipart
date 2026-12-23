#!/usr/bin/env perl
use Mojo::Base -strict, -signatures;
use Mojo::Log;
use Mojo::Promise;
use Mojo::UserAgent;

my $log = Mojo::Log->new;
my $ua = Mojo::UserAgent->new;
my $concurrency = shift // 5;
die "Usage: perl mock-client.pl [concurrency]\n" if @ARGV || $concurrency !~ /\A[1-9][0-9]*\z/;

my @members = map { sprintf 'file-%04d.bin', $_ } 1 .. 12;
my $body = 'x' x 65536;

sub upload_member_p ($name) {
  my $url = "http://127.0.0.1:3009/objects/$name";

  Mojo::Promise->resolve->then(sub {
    $log->info("START $name");
    $ua->head_p($url);
  })->then(sub ($head) {
    my $code = $head->result->code;
    $log->info("HEAD  $name $code");
    return 'skipped' if $code == 200;
    die "HEAD  $name $code\n" unless $code == 404;
    return $ua->put_p($url => $body);
  })->then(sub ($put) {
    return $put unless ref $put;
    my $res = $put->result;
    $log->info(sprintf "PUT  $name %s", $res->code);
    die "PUT   $name " . $res->code . "\n" unless $res->is_success;
    $ua->head_p($url);
  })->then(sub ($head) {
    return $head unless ref $head;
    my $code = $head->result->code;
    $log->info("HEAD  $name $code");
    return 'uploaded' if $code == 200;
    die "HEAD  $name $code\n" unless $code == 404 || (rand() < 0.20);
    return 'failed';
  })->catch(sub ($err) {
    die "$err\n" if $err =~ /connection refused/i;
    $log->error($err=~s/\s+$//r);
    return 'error';
  });
}

Mojo::Promise->map({concurrency => $concurrency}, \&upload_member_p, @members)->then(sub (@results) {
  my $uploaded = grep { $_->[0] eq 'uploaded' } @results;
  my $skipped  = grep { $_->[0] eq 'skipped'  } @results;
  my $failed   = grep { $_->[0] eq 'failed'   } @results;
  my $error    = grep { $_->[0] eq 'error'    } @results;
  $log->info(sprintf "uploaded=%02d skipped=%02d failed=%02d error=%02d attemped=%02d", $uploaded, $skipped, $failed, $error, scalar(@results));
})->catch(sub ($err) {
  $log->fatal("FATAL: $err");
})->wait;
