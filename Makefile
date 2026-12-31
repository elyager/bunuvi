APP      := Bunuvi
AUTO_SIGNING_IDENTITY := $(shell security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p; s/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1)
SIGNING_IDENTITY ?= $(if $(AUTO_SIGNING_IDENTITY),$(AUTO_SIGNING_IDENTITY),-)
RELEASE_SIGNING_IDENTITY ?=
BUILDDIR := .build/release
XCODE_PRODUCTS := .build/xcode/Build/Products/Release
SPARKLE_FRAMEWORK := .build/xcode-packages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework
BUNDLE   := $(BUILDDIR)/$(APP).app
LOCAL_SIGNING = CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
RELEASE_SETTINGS = ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO DEAD_CODE_STRIPPING=YES

.PHONY: build test bundle run stop clean install

build:
	xcodebuild -skipPackagePluginValidation -skipMacroValidation -scheme Bunuvi -configuration Release -destination 'platform=macOS' -derivedDataPath .build/xcode -clonedSourcePackagesDirPath .build/xcode-packages $(RELEASE_SETTINGS) $(LOCAL_SIGNING) build
	mkdir -p $(BUILDDIR)
	cp $(XCODE_PRODUCTS)/$(APP) $(BUILDDIR)/$(APP)
	cp -R $(XCODE_PRODUCTS)/*.bundle $(BUILDDIR)/

test:
	xcodebuild -skipPackagePluginValidation -skipMacroValidation -scheme Bunuvi -configuration Release -destination 'platform=macOS' -derivedDataPath .build/xcode -clonedSourcePackagesDirPath .build/xcode-packages -only-testing:BunuviTests $(RELEASE_SETTINGS) $(LOCAL_SIGNING) ENABLE_TESTABILITY=YES test

bundle: build
	rm -rf $(BUNDLE)
	mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources $(BUNDLE)/Contents/Frameworks
	cp $(BUILDDIR)/$(APP) $(BUNDLE)/Contents/MacOS/$(APP)
	cp Resources/Info.plist $(BUNDLE)/Contents/Info.plist
	cp Resources/AppIcon.icns $(BUNDLE)/Contents/Resources/AppIcon.icns
	cp -R $(BUILDDIR)/*.bundle $(BUNDLE)/Contents/Resources/
	ditto $(SPARKLE_FRAMEWORK) $(BUNDLE)/Contents/Frameworks/Sparkle.framework
	install_name_tool -add_rpath @executable_path/../Frameworks $(BUNDLE)/Contents/MacOS/$(APP) 2>/dev/null || true
	codesign --force --timestamp=none --entitlements Resources/Bunuvi.entitlements --sign "$(SIGNING_IDENTITY)" "$(BUNDLE)"

.PHONY: dmg release release-beta check-release-signing
check-release-signing:
	@case "$(RELEASE_SIGNING_IDENTITY)" in \
		"Developer ID Application: "?*) ;; \
		*) echo 'Set RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)" to build a release DMG.' >&2; exit 1 ;; \
	esac

dmg: check-release-signing
	$(MAKE) bundle
	sh Scripts/make-dmg.sh "$(BUNDLE)" "$(RELEASE_SIGNING_IDENTITY)"

release: check-release-signing
	$(MAKE) dmg RELEASE_SIGNING_IDENTITY="$(RELEASE_SIGNING_IDENTITY)"
	sh Scripts/release.sh

release-beta: check-release-signing
	$(MAKE) dmg RELEASE_SIGNING_IDENTITY="$(RELEASE_SIGNING_IDENTITY)"
	sh Scripts/release.sh --beta

run: bundle stop
	open $(BUNDLE)

install: bundle stop
	rm -rf /Applications/$(APP).app
	cp -R $(BUNDLE) /Applications/$(APP).app
	open /Applications/$(APP).app

stop:
	-pkill -x $(APP) 2>/dev/null; true

clean:
	rm -rf .build

# Standalone benchmark executable and bundle; does not build or copy Bunuvi.
.PHONY: model-lab test-model-lab setup-phonon setup-mlx-audio setup-tinyasr
PHONON_PYTHON ?= python3.11
MLX_AUDIO_PYTHON ?= python3.13
setup-phonon:
	$(PHONON_PYTHON) -m venv .build/phonon-venv
	.build/phonon-venv/bin/python3 -m pip install 'fermion-research[mlx]==0.2.13'

setup-mlx-audio:
	$(MLX_AUDIO_PYTHON) -m venv .build/mlx-audio-venv
	.build/mlx-audio-venv/bin/python3 -m pip install 'mlx-audio==0.6.10' soundfile

setup-tinyasr:
	mkdir -p .build/tinyasr/models
	if [ ! -d .build/tinyasr/src/.git ]; then \
		git clone --depth 1 --filter=blob:none --sparse https://github.com/dkaraush/tinyasr.git .build/tinyasr/src && \
		(cd .build/tinyasr/src && git sparse-checkout set src include); \
	fi
	(cd .build/tinyasr/src && cargo build --release --features c-api)
	cc -shared -Wl,-all_load .build/tinyasr/src/target/release/libtinyasr.a -o .build/tinyasr/libtinyasr.dylib
	for f in en-es-it-pt.tzf silero_vad.onnx tinylid.bin; do \
		if [ ! -f ".build/tinyasr/models/$$f" ]; then \
			curl -fsSL "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/$$f.gz" | gunzip > ".build/tinyasr/models/$$f.tmp" && \
			mv ".build/tinyasr/models/$$f.tmp" ".build/tinyasr/models/$$f"; \
		fi; \
	done

model-lab:
	xcodebuild -skipPackagePluginValidation -skipMacroValidation -scheme ModelLab -configuration Release -destination 'platform=macOS' -derivedDataPath .build/xcode -clonedSourcePackagesDirPath .build/xcode-packages $(RELEASE_SETTINGS) $(LOCAL_SIGNING) build
	mkdir -p "$(BUILDDIR)/Model Lab.app/Contents/MacOS" "$(BUILDDIR)/Model Lab.app/Contents/Resources"
	cp "$(XCODE_PRODUCTS)/ModelLab" "$(BUILDDIR)/ModelLab"
	cp -R $(XCODE_PRODUCTS)/*.bundle $(BUILDDIR)/
	cp "$(BUILDDIR)/ModelLab" "$(BUILDDIR)/Model Lab.app/Contents/MacOS/ModelLab"
	cp Resources/ModelLab-Info.plist "$(BUILDDIR)/Model Lab.app/Contents/Info.plist"
	cp Resources/AppIcon.icns "$(BUILDDIR)/Model Lab.app/Contents/Resources/AppIcon.icns"
	cp -R $(XCODE_PRODUCTS)/*.bundle "$(BUILDDIR)/Model Lab.app/Contents/Resources/"
	codesign --force --timestamp=none --sign "$(SIGNING_IDENTITY)" "$(BUILDDIR)/Model Lab.app"

test-model-lab:
	xcodebuild -skipPackagePluginValidation -skipMacroValidation -scheme ModelLab -configuration Release -destination 'platform=macOS' -derivedDataPath .build/xcode -clonedSourcePackagesDirPath .build/xcode-packages -only-testing:ModelLabTests $(RELEASE_SETTINGS) $(LOCAL_SIGNING) ENABLE_TESTABILITY=YES test

# Run sequentially, including under make -j: both Swift suites share build products.
.PHONY: check test-benchmarks
check:
	$(MAKE) test
	$(MAKE) test-model-lab
	$(MAKE) test-benchmarks

test-benchmarks:
	PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Benchmarks -p 'test_*.py'
