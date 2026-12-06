.PHONY: build clean

build:
	./macos/build.sh

clean:
	find build dist -depth -delete 2>/dev/null || true
