PREFIX     ?= /usr/local
SBINDIR    ?= $(PREFIX)/sbin
SYSCONFDIR ?= /etc
UNITDIR    ?= /etc/systemd/system
SHELLCHECK ?= shellcheck

SCRIPTS := src/loadbal.sh tests/run.sh tests/mocks/xe tests/mocks/xl tests/mocks/sleep

.PHONY: all check lint test install uninstall

all: check

check: lint test

lint:
	$(SHELLCHECK) $(SCRIPTS)

test:
	tests/run.sh

install:
	install -D -m 0755 src/loadbal.sh $(DESTDIR)$(SBINDIR)/xen-loadbal
	install -D -m 0644 systemd/xen-loadbal.service $(DESTDIR)$(UNITDIR)/xen-loadbal.service
	@if [ ! -e $(DESTDIR)$(SYSCONFDIR)/xen-loadbal/loadbal.conf ]; then \
		install -D -m 0600 etc/loadbal.conf.example $(DESTDIR)$(SYSCONFDIR)/xen-loadbal/loadbal.conf; \
		echo "Installed default config: edit $(SYSCONFDIR)/xen-loadbal/loadbal.conf (SERVER_ID)"; \
	fi

uninstall:
	rm -f $(DESTDIR)$(SBINDIR)/xen-loadbal $(DESTDIR)$(UNITDIR)/xen-loadbal.service
