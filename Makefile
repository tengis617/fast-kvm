SHELL = /bin/bash
APP = build/Release/Build/Products/Release/Perihelion.app
PORT ?= 8450
BUILD = xcodebuild -project Perihelion.xcodeproj -scheme Perihelion -destination 'platform=macOS,arch=arm64' -quiet

.PHONY: app run test bench mock smoke

app: ## Build the Release app
	xcodegen -q
	$(BUILD) -configuration Release -derivedDataPath build/Release build

run: app
	open $(APP)

test: ## Unit tests, plus end-to-end tests against the mock KVM
	@swift build --build-tests
	@uv run -q Tools/mock_kvm.py --port $(PORT) & \
	pid=$$!; trap "kill $$pid" EXIT; \
	for i in $$(seq 60); do curl -sk -m 1 -o /dev/null https://localhost:$(PORT)/mock/inputs && break; sleep 0.5; done; \
	KVM_MOCK=localhost:$(PORT) swift test --skip-build

bench: ## make bench HOST=glkvm.local [PIN=<fingerprint>]; asks for the password
	@swift build -c release --product kvm-bench
	@read -s -p "Password: " KVM_PASSWORD && echo && export KVM_PASSWORD && \
	.build/release/kvm-bench $(HOST) $(if $(PIN),--pin $(PIN))

mock: ## Run the mock KVM (admin / mock)
	uv run Tools/mock_kvm.py --port $(PORT)

smoke: ## Open a debug build already connected to a running `make mock`
	xcodegen -q
	$(BUILD) -configuration Debug -derivedDataPath build/Debug build
	KVM_AUTOCONNECT=localhost:$(PORT) KVM_PASSWORD=mock \
	KVM_PIN=$$(openssl x509 -in Tools/.cache/cert.pem -noout -fingerprint -sha256 | cut -d= -f2) \
	build/Debug/Build/Products/Debug/Perihelion.app/Contents/MacOS/Perihelion -showStats YES
