PREFIX ?= $(HOME)/.local
.PHONY: build install uninstall release
build:
	swift build -c release
install: build
	mkdir -p $(PREFIX)/bin
	install -m 755 "$$(swift build -c release --show-bin-path)/raymarch-transcribe" $(PREFIX)/bin/raymarch-transcribe
uninstall:
	rm -f $(PREFIX)/bin/raymarch-transcribe
release:
	scripts/release.sh $(VERSION)
