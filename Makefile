SHELL = /bin/bash
APP = build/Release/Build/Products/Release/fast-kvm.app
PORT ?= 8450
LAG_PORT = $(shell expr $(PORT) + 1)
BUILD = xcodebuild -project fast-kvm.xcodeproj -scheme fast-kvm -destination 'platform=macOS,arch=arm64' -quiet

.PHONY: app run test bench delay timing mock smoke

app: ## Build the Release app
	xcodegen -q
	$(BUILD) -configuration Release -derivedDataPath build/Release build

run: app
	open $(APP)

test: ## Unit tests, plus end-to-end tests against two mock KVMs (PORT and PORT+1)
	@swift build --build-tests
	@uv run -q Tools/test_kvm_timing.py
	@uv run -q Tools/test_plugin.py
	@uv run -q Tools/mock_kvm.py --port $(PORT) & pid=$$!; \
	trap 'kill $$pid $$lag' EXIT; \
	for i in $$(seq 60); do curl -sk -m 1 -o /dev/null https://localhost:$(PORT)/mock/inputs && break; sleep 0.5; done; \
	uv run -q Tools/mock_kvm.py --port $(LAG_PORT) --lag 50 --busy & lag=$$!; \
	for i in $$(seq 60); do curl -sk -m 1 -o /dev/null https://localhost:$(LAG_PORT)/mock/inputs && break; sleep 0.5; done; \
	KVM_MOCK=localhost:$(PORT) KVM_LAG_MOCK=localhost:$(LAG_PORT) swift test --skip-build

delay: ## make delay HOST=glkvm.local [PIN=<fingerprint>]; moves the remote pointer and times the picture
	@swift build -c release --product kvm-bench
	@read -s -p "Password: " KVM_PASSWORD && echo && export KVM_PASSWORD && \
	.build/release/kvm-bench $(HOST) $(if $(PIN),--pin $(PIN)) --delay

bench: ## make bench HOST=glkvm.local [PIN=<fingerprint>]; asks for the password
	@swift build -c release --product kvm-bench
	@read -s -p "Password: " KVM_PASSWORD && echo && export KVM_PASSWORD && \
	.build/release/kvm-bench $(HOST) $(if $(PIN),--pin $(PIN))

timing: ## make timing HOST=glkvm.local; times each stage inside the KVM over SSH, changing nothing
	ssh root@$(HOST) python3 - < Tools/kvm_timing.py

mock: ## Run the mock KVM (admin / mock)
	uv run Tools/mock_kvm.py --port $(PORT)

smoke: ## Open a debug build already connected to a running `make mock`
	xcodegen -q
	$(BUILD) -configuration Debug -derivedDataPath build/Debug build
	KVM_AUTOCONNECT=localhost:$(PORT) KVM_PASSWORD=mock \
	KVM_PIN=$$(openssl x509 -in Tools/.cache/cert.pem -noout -fingerprint -sha256 | cut -d= -f2) \
	build/Debug/Build/Products/Debug/fast-kvm.app/Contents/MacOS/fast-kvm -showStats YES
