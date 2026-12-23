PERL ?= perl
PROVE ?= prove
.PHONY: test check local

test:
	$(PROVE) -Ivendor/Mojo-Tar-scan/lib -Ilocal/lib -Ilib -r t

check:
	$(PERL) -c bin/s3-multipart
	$(PERL) -Ilocal/lib -MIO::Socket::SSL=2.009 -MNet::SSLeay -e 'print "TLS available\n"'

local:
	cd vendor && sha256sum -c SHA256SUMS
	mkdir -p local/lib
	set -e; for archive in vendor/*.tar.gz; do \
	  dist=$$(basename "$$archive" .tar.gz); \
	  tar --warning=no-unknown-keyword -xzf "$$archive" --strip-components=1 -C local "$$dist/lib"; \
	done

.PHONY: test-large
test-large:
	$(PROVE) -Ivendor/Mojo-Tar-scan/lib -Ilocal/lib -Ilib -v xt/large.t

