package Mojo::Tar;
use Mojo::Base 'Mojo::EventEmitter', -signatures;

use Carp  qw(croak);
use Fcntl qw(SEEK_SET);
use Mojo::Collection;
use Mojo::Tar::File;
use Scalar::Util qw(blessed);

use constant DEBUG          => !!$ENV{MOJO_TAR_DEBUG};
use constant TAR_BLOCK_SIZE => 512;
use constant TAR_BLOCK_PAD  => "\0" x TAR_BLOCK_SIZE;

our $VERSION = '0.01';

has is_complete => 0;

sub create ($self) {
  my ($current, $handle, $header, $idx, $read) = (undef, undef, '', -1, 0);
  my $cb = sub (@) {
    unless ($current //= $self->files->[++$idx]) {
      return ''                 if $self->is_complete;
      warn "[tar:create] EOF\n" if DEBUG;
      return $self->is_complete(1) && TAR_BLOCK_PAD . TAR_BLOCK_PAD;
    }
    unless ($header) {
      warn "[tar:create] Adding @{[$current->asset]}\n" if DEBUG;
      $self->emit(adding => $current);
      return $header = $current->to_header;
    }

    $handle //= $current->asset->open('<');
    my $r = $handle->sysread(my $buffer, 131072) // croak "Unable to read @{[$current->asset]}: $!";
    $read += $r;
    return $buffer if length $buffer;

    warn "[tar:create] Added @{[$current->asset]} ($read)\n" if DEBUG;
    $self->emit(added => $current);
    ($current, $handle, $header) = (undef, undef, '');
    return __SUB__->();
  };

  return $self->is_complete(0) && $cb;
}

sub extract ($self, $bytes) {
  $self->{buf} .= $bytes;

  while (length($self->{buf}) >= TAR_BLOCK_SIZE) {

    # Extended headers describe members, but are not members themselves.
    if (my $ext = $self->{extension}) {
      my $size   = $ext->size;
      my $padded = _padded($size);
      last if length($self->{buf}) < $padded;
      my $data = substr $self->{buf}, 0, $padded, '';
      delete $self->{extension};
      $self->_read_extension($ext->type, substr $data, 0, $size);
      next;
    }

    my $block = substr $self->{buf}, 0, TAR_BLOCK_SIZE, '';

    if (my $file = $self->{current}) {
      $file->add_block($block);
      $self->emit(extracted => delete $self->{current}) if $file->is_complete;
    }
    elsif ($block eq TAR_BLOCK_PAD) {
      warn "[tar:extract] Got tar pad block\n" if DEBUG;
      delete @$self{qw(local_fields global_fields)};
      $self->{buf} = '';
      return $self->is_complete(1);
    }
    else {
      my $file = $self->_header($block) or next;
      push @{$self->files}, $file;
      $self->is_complete(0)->emit(extracting => $file);
      $file->size ? ($self->{current} = $file) : $self->emit(extracted => $file);
    }
  }

  return $self;
}

sub files ($self, $files = undef) {
  return $self->{files} //= Mojo::Collection->new unless $files;

  my $c = $self->{files} = Mojo::Collection->new;
  for my $file (@$files) {
    if (blessed($file) && $file->isa('Mojo::Tar::File')) {
      push @$c, $file;
    }
    else {
      push @$c, Mojo::Tar::File->new->asset(Mojo::File->new("$file"))->path("$file");
    }
  }

  return $self;
}

sub looks_like_tar ($self, $bytes) {
  state $padding = "\0" x TAR_USTAR_PADDING_LEN;
  return
      length($bytes) < TAR_BLOCK_SIZE                                          ? 0
    : substr($bytes, TAR_USTAR_PADDING_POS, TAR_USTAR_PADDING_LEN) ne $padding ? 0
    : Mojo::Tar::File->new->valid_checksum($bytes)                             ? 1
    :                                                                            0;
}

sub new ($class, @attrs) {
  my $self = $class->SUPER::new(@attrs);
  $self->files($self->{files}) if $self->{files};
  return $self;
}

sub scan ($self, $fh) {
  croak 'Expected an uncompressed regular file' unless -f $fh;
  my $end = -s $fh;
  my $pos = 0;
  $self->is_complete(0);
  local $self->{extension};
  local $self->{local_fields};
  local $self->{global_fields};

  while (1) {
    defined sysseek($fh, $pos, SEEK_SET) or croak "Cannot seek to byte $pos: $!";
    my $block = _read_exact($fh, TAR_BLOCK_SIZE);
    if ($block eq TAR_BLOCK_PAD) {
      croak 'Missing second tar end marker'
        unless _read_exact($fh, TAR_BLOCK_SIZE) eq TAR_BLOCK_PAD;
      croak 'Orphan extended header' if $self->{local_fields};
      return $self->is_complete(1);
    }

    my $file = $self->_header($block, $pos);
    if (my $ext = delete $self->{extension}) {
      $self->_read_extension($ext->type, _read_exact($fh, $ext->size));
      $pos = $ext->data_offset + _padded($ext->size);
      next;
    }
    croak "Unsupported tar type at byte $pos" unless $file->type =~ /\A[0-7]\z/;
    croak "Truncated member at byte $pos" if $file->size > $end - $file->data_offset;
    $pos = $file->data_offset + _padded($file->size);
    $self->emit(member => $file);
  }
}

sub _header ($self, $block, $pos = undef) {
  my $file = Mojo::Tar::File->new->from_header($block, $pos);
  croak 'Negative tar member size' if $file->size < 0;
  if ($file->type =~ /\A[LKxg]\z/) {
    croak 'Tar extended header exceeds 16 MiB' if $file->size > 16 * 1024 * 1024;
    $self->{extension} = $file;
    $self->is_complete(0);
    return undef;
  }

  my $local  = delete $self->{local_fields};
  my %fields = (%{$self->{global_fields} // {}}, %{$local // {}});
  $file->path($fields{path})        if length $fields{path};
  $file->symlink($fields{linkpath}) if length $fields{linkpath};
  $file->size(0 + $fields{size})    if length $fields{size};
  return $file;
}

sub _padded ($size) { $size + (-$size % TAR_BLOCK_SIZE) }

sub _read_exact ($fh, $len) {
  my $buf = '';
  while (length($buf) < $len) {
    my $left = $len - length $buf;
    my $n    = sysread $fh, $buf, ($left < 131072 ? $left : 131072), length $buf;
    croak "Cannot read tar archive: $!" unless defined $n;
    croak 'Truncated tar archive'       unless $n;
  }
  return $buf;
}

sub _read_extension ($self, $type, $data) {
  if ($type eq 'L' || $type eq 'K') {
    $data =~ s/\0.*\z//s;
    $self->{local_fields}{$type eq 'L' ? 'path' : 'linkpath'} = $data;
    return;
  }

  # A pax length includes the decimal length itself and the final newline.
  # Names can contain embedded newlines and equals signs.
  my $fields = $self->{$type eq 'g' ? 'global_fields' : 'local_fields'} //= {};
  while (length $data) {
    my ($len) = $data =~ /^([0-9]+) /;
    croak 'Invalid pax record length' unless defined $len && $len >= 5 && $len <= length $data;
    my $record = substr $data, 0, $len, '';
    my ($key, $value) = $record =~ /^[0-9]+ ([^=]+)=(.*)\n\z/s or croak 'Invalid pax record';
    croak 'Sparse archives are unsupported' if $key =~ /^(?:GNU\.sparse|SCHILY\.realsize)/;
    next unless $key eq 'path' || $key eq 'linkpath' || $key eq 'size';
    croak 'Invalid pax size'        if $key eq 'size' && length($value) && $value !~ /\A[0-9]+\z/;
    croak 'Invalid pax record name' if index($value, "\0") >= 0;
    $fields->{$key} = $value;
  }
}

1;

=encoding utf8

=head1 NAME

Mojo::Tar - Stream your (ustar) tar files

=head1 SYNOPSIS

=head2 Create

  use Mojo::Tar
  my $tar = Mojo::Tar->new;

  $tar->on(adding => sub ($self, $file) {
    warn sprintf qq(Adding "%s" %sb to archive\n), $file->path, $file->size;
  });

  my $cb = $tar->files(['a.baz', 'b.foo'])->create;
  open my $fh, '>', '/path/to/my-archive.tar';
  while (length(my $chunk = $cb->())) {
    print {$fh} $chunk;
  }

=head2 Extract

  use Mojo::Tar
  my $tar = Mojo::Tar->new;

  $tar->on(extracted => sub ($self, $file) {
    warn sprintf qq(Extracted "%s" %sb\n), $file->path, $file->size;
  });

  open my $fh, '<', '/path/to/my-archive.tar';
  while (1) {
    sysread $fh, my ($chunk), 512 or die $!;
    $tar->extract($chunk);
  }

=head1 DESCRIPTION

L<Mojo::Tar> can create and extract L<ustar|http://www.gnu.org/software/tar/manual/tar.html>
tar files as a stream. This can be useful if for example your webserver is
receiving a big tar file and you don't want to exhaust the memory while
reading it.

L</scan> and L</extract> also read GNU long names, link targets and binary
sizes and the C<path>, C<linkpath> and C<size> fields in pax extended headers.
Sparse files are unsupported.
L</create> still uses the ustar format.

Note that this module is currently EXPERIMENTAL, but the API will only change
if major design issues is discovered.

=head1 EVENTS

=head2 added

  $tar->on(added => sub ($tar, $file) { ... });

Emitted after the callback from L</create> has returned all the content of the C<$file>.

=head2 adding

  $tar->on(adding => sub ($tar, $file) { ... });

Emitted right before the callback from L</create> returns the tar header for the
C<$file>.

=head2 extracted

  $tar->on(extracted => sub ($tar, $file) { ... });

Emitted when L</extract> has read the complete content of the file.

=head2 extracting

  $tar->on(extracting => sub ($tar, $file) { ... });

Emitted when L</extract> has read the tar header for a L<Mojo::Tar::File>. This
event can be used to set the L<Mojo::Tar::File/asset> to something else than a
temp file.

=head2 member

  $tar->on(member => sub ($tar, $file) {
    say join ' ', $file->path, $file->data_offset, $file->size;
  });

Emitted once per member by L</scan>, including directories and links. The
L<Mojo::Tar::File> has its resolved name, size, header offset and data offset.
Use L<Mojo::Tar::File/is_file> to select regular and contiguous files.
Extended headers are consumed internally.

=head1 ATTRIBUTES

=head2 files

  $tar = $tar->files(Mojo::Collection->new('a.file', ...)]);
  $tar = $tar->files([Mojo::File->new]);
  $tar = $tar->files([Mojo::Tar::File->new, ...]);
  $collection = $tar->files;

This attribute holds a L<Mojo::Collection> of L<Mojo::Tar::File> objects which
is used by either L</create> or L</extract>.

Setting this attribute will make sure each item is a L<Mojo::Tar::File> object,
even if the original list contained a L<Mojo::File> or a plain string.

=head2 is_complete

  $bool = $tar->is_complete;

True when the callback from L</create> has returned the whole tar-file or when
L</extract> thinks the whole tar file has been read, or after L</scan> has
reached the end of the archive.

Note that because of this, L</create> and L</extract> should not be called on
the same object.

=head1 METHODS

=head2 create

  $cb = $tar->create;

This method will take L</files> and return a callback that will return a chunk
of the tar file each time it is called, and an empty string when all files has
been processed. Example:

  while (length(my $chunk = $cb->())) {
    warn sprintf qq(Got %sb of tar data\n), length $chunk;
  }

The L</adding> and L</added> events will be emitted for each file. In addition
L</is_complete> will be set when all the L</files> has been processed.

=head2 extract

  $tar = $tar->extract($bytes);

Used to parse C<$bytes> and turn the information into L<Mojo::Tar::File>
objects which are emitted as L</extracting> and L</extracted> events.

Both events and L</files> expose the full member name in L<Mojo::Tar::File/path>
and the link target in L<Mojo::Tar::File/symlink> as bytes. Extended headers
do not generate file events. Each extended header is buffered separately.
Headers with more than 16 MiB of metadata and malformed pax records cause
an exception.

=head2 looks_like_tar

  $bool = $tar->looks_like_tar($bytes);

Returns true if L<Mojo::Tar> thinks C<$bytes> looks like the beginning of a
tar stream. Currently this checks if C<$bytes> is at least 512 bytes long and
the checksum value in the tar header is correct.

=head2 new

  $tar = Mojo::Tar->new(\%attrs);
  $tar = Mojo::Tar->new(%attrs);

Used to create a new L<Mojo::Tar> object. L</files> will be normalized.

=head2 scan

  open my $fh, '<:raw', 'archive.tar' or die $!;
  my $tar = Mojo::Tar->new;
  $tar->on(member => sub ($tar, $file) {
    return unless $file->is_file;
    say $file->path;
  });
  $tar->scan($fh);

Scan a seekable, uncompressed regular file from byte zero. Reads headers and
extension metadata and seeks past member data. The scan emits L</member>
without creating assets, accumulating entries in L</files> or emitting
extraction events. The caller owns the handle, which is left after the
two end blocks on success.

Returns the tar object. Invalid checksums, unsupported types, malformed
extensions, truncated input and I/O failures cause an exception. Callbacks
may have run before an error is detected. This method is synchronous.

=head1 AUTHOR

Jan Henning Thorsen

=head1 COPYRIGHT AND LICENSE

Copyright (C) Jan Henning Thorsen

This program is free software, you can redistribute it and/or modify it under
the terms of the Artistic License version 2.0.

=head1 SEE ALSO

L<Archive::Tar>

=cut
