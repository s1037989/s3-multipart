#!/usr/bin/env perl
use Mojolicious::Lite -signatures;
use Mojo::File qw(path);
use Mojo::IOLoop;

my $put_delay  = shift // 30;
my $head_delay = shift // 0;
die "Usage: perl mock-server.pl [PUT_seconds] [HEAD_seconds]\n"
  if @ARGV || grep { !/\A\d+(?:\.\d+)?\z/ } ($put_delay, $head_delay);

my $dir = path('objects')->make_path;
app->max_request_size(0);

# Discard incoming body chunks before Mojo can buffer them in a temp file.
hook after_build_tx => sub ($tx, $app) {
  $tx->req->content->auto_upgrade(0)->unsubscribe('read')->on(read => sub { });
};

any '/objects/#name' => sub ($c) {
  $c->res->headers->header('X-Mock-Bytes' => $c->req->headers->content_length);
  my $name = $c->stash('name');
  return $c->rendered(400) unless $name =~ /\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/;

  my $file = $dir->child($name);
  my $method = $c->req->method;
  return $c->rendered(400) if $c->req->error;
  return $c->rendered(405) unless $method eq 'HEAD' || $method eq 'PUT';

  my $reply = sub {
    return $c->rendered(400) if -l $file || (rand() < 0.20);
    return $c->rendered(!-f $file ? 404 : (rand() < 0.20) ? 404 : 200) if $method eq 'HEAD';
    $file->touch;
    $c->rendered(200);
  };

  my $delay = $method eq 'HEAD' ? $head_delay : $put_delay;
  return $reply->() unless $delay;

  $c->inactivity_timeout($delay + 10)->render_later;
  my $timer = Mojo::IOLoop->timer($delay => $reply);
  $c->tx->on(finish => sub { Mojo::IOLoop->remove($timer) });
};

app->start('daemon', '-l', 'http://127.0.0.1:3009');
