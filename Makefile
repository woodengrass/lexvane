SHELL := /bin/bash

UNAME := $(shell uname -s)
SWIFT := swift
ifeq ($(UNAME),Darwin)
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
SWIFT := xcrun swift
endif

DERIVED_DATA ?= .agent/build
XCODEBUILD := xcodebuild -scheme Lexvane -derivedDataPath "$(DERIVED_DATA)" CODE_SIGNING_ALLOWED=NO
TOOLS := CurrentRecheck QuestionQualityAudit QuestionRevision ReviewDisambiguate WritingExclusion ContentKit/Migrations
# The vocabulary integration fixtures also extract a real synthetic PDF.
PDF_TESTS := VocabularyCommandsTests|VocabularyRevisionTests|IdentityCoverageTests/test(InvalidPDFUsesTypedFailure|LocalSyntheticPDFExtractsWithByteHash)

# Stream test output; Swift Testing can report zero after a successful XCTest run.
XCTEST := awk '{ print; fflush() } /^[[:space:]]*Executed [1-9][0-9]* tests?([ ,]|$$)/ { ran=1 } \
	END { if (!ran) { print "Missing nonzero XCTest summary" > "/dev/stderr"; exit 1 } }'

.PHONY: check check-reports check-site check-debug check-debug-unit check-debug-ui check-release-simulator check-tools check-swift-tools check-pdf-tests check-python-tools
check: check-reports check-site
	@$(MAKE) --no-print-directory check-debug
	@$(MAKE) --no-print-directory check-release-simulator
	@$(MAKE) --no-print-directory check-tools

check-debug-unit check-debug-ui: DEBUG_TEST_TIMEOUTS := -test-timeouts-enabled YES \
	-default-test-execution-time-allowance 180 -maximum-test-execution-time-allowance 300
check-debug-unit: DEBUG_TEST_SELECTION := -skip-testing:LexvaneUITests
check-debug-ui: DEBUG_TEST_SELECTION := -only-testing:LexvaneUITests

check-debug check-debug-unit check-debug-ui:
	set -eo pipefail; \
	if [[ -z "$$UDID" ]]; then \
		UDID=$$(xcrun simctl list devices available | awk '\
			/^-- / { ios = ($$2 == "iOS" && $$3+0 >= 18) } \
			ios && $$1 == "iPhone" && !id { id=$$(NF-1); gsub(/[()]/, "", id) } \
			END { print id }'); \
	fi; \
	$(XCODEBUILD) -configuration Debug -destination "platform=iOS Simulator,id=$${UDID:?No available iOS 18+ iPhone simulator}" \
		-parallel-testing-enabled NO $(DEBUG_TEST_TIMEOUTS) $(DEBUG_TEST_SELECTION) test 2>&1 | $(XCTEST)

check-release-simulator:
	$(XCODEBUILD) -configuration Release -destination 'generic/platform=iOS Simulator' build

check-tools: check-swift-tools check-python-tools
ifeq ($(UNAME),Darwin)
check-tools: check-pdf-tests
endif

check-swift-tools:
	set -o pipefail; $(SWIFT) test --package-path tools/ContentKit --skip '$(PDF_TESTS)' 2>&1 | $(XCTEST)
	set -o pipefail; $(SWIFT) test --package-path tools/ProvenanceRepair 2>&1 | $(XCTEST)
	set -e; for tool in $(TOOLS); do \
		echo "Building tools/$$tool"; \
		$(SWIFT) build --package-path "tools/$$tool"; \
	done

check-pdf-tests:
	set -o pipefail; $(SWIFT) test --package-path tools/ContentKit --filter '$(PDF_TESTS)' 2>&1 | $(XCTEST)

check-python-tools:
	set -o pipefail; python3 -m unittest discover -v -s tools/ContentKit 2>&1 | \
		awk '{ print } /^Ran [1-9][0-9]* tests? in / { ran=1 } \
			END { if (!ran) { print "No Python tool tests ran" > "/dev/stderr"; exit 1 } }'

check-reports:
	set -o pipefail; npm --prefix services/reports test | awk '{ print } /^# pass [1-9][0-9]*$$/ { ran=1 } \
		END { if (!ran) { print "No passing Worker tests" > "/dev/stderr"; exit 1 } }'

check-site:
	node services/site/build.js --preview

RELEASE_BUILD := xcodebuild -quiet -scheme Lexvane -configuration Release -destination 'generic/platform=iOS' \
	'OTHER_SWIFT_FLAGS=$$(inherited) -D LEXVANE_PRODUCTION_REPORTS' \
	$${LexvanePrivacyPolicyURL:+"LexvanePrivacyPolicyURL=$$LexvanePrivacyPolicyURL"} \
	$${LexvanePrivacyContact:+"LexvanePrivacyContact=$$LexvanePrivacyContact"}
RELEASE_DERIVED_DATA ?= .agent/release-preflight
RELEASE_APP := $(RELEASE_DERIVED_DATA)/Build/Products/Release-iphoneos/Lexvane.app
RELEASE_ARCHIVE := .agent/Lexvane.xcarchive
ARCHIVED_APP := $(RELEASE_ARCHIVE)/Products/Applications/Lexvane.app
VOCABULARY ?= .agent/vocabulary-release/LexvaneVocabulary.json

.PHONY: check-vocabulary check-release archive-release
check-vocabulary:
	@mkdir -p .agent
	@rm -f .agent/vocabulary-check.jsonl
	xcrun swiftc -O -whole-module-optimization \
		Lexvane/{Study,StudyHistory,SQLiteProbeStore,DailyPlan,Exercise,Memory,Personalization,Duration,Planning,Exams,Insights,Forecast,BundledVocabulary}.swift \
		tools/ContentKit/Sources/VocabularyFormat/VocabularyFormat.swift tools/VocabularyCheck/main.swift -o .agent/VocabularyCheck
	@set -e; trap 'rm -f .agent/vocabulary-check.jsonl.tmp' EXIT; \
	.agent/VocabularyCheck "$(VOCABULARY)" $(if $(BUNDLED_INDEX),"$(BUNDLED_INDEX)") > .agent/vocabulary-check.jsonl.tmp; \
	mv .agent/vocabulary-check.jsonl.tmp .agent/vocabulary-check.jsonl; \
	tail -n 1 .agent/vocabulary-check.jsonl

check-release: check-debug-ui
	@rm -f .agent/vocabulary-check.jsonl
	$(RELEASE_BUILD) -derivedDataPath "$(RELEASE_DERIVED_DATA)" CODE_SIGNING_ALLOWED=NO clean build
	status=0; \
	xcrun swift tools/ReleaseCheck/main.swift "$(RELEASE_APP)" || status=1; \
	bash tools/ReleaseCheck/test-privacy.sh "$(RELEASE_APP)" || status=1; \
	if xcrun swift run --package-path tools/ContentKit contentkit vocabulary verify --root content \
		--pack .agent/vocabulary-release/LexvaneVocabulary.json; then \
		make check-vocabulary VOCABULARY=.agent/vocabulary-release/LexvaneVocabulary.json BUNDLED_INDEX="$(RELEASE_APP)/LexvaneVocabulary.index" || status=1; \
	else status=1; fi; \
	exit $$status

archive-release: check-release
	@if [[ -e "$(RELEASE_ARCHIVE)" || -L "$(RELEASE_ARCHIVE)" ]]; then \
		echo "阻塞：拒絕覆寫 $(RELEASE_ARCHIVE)" >&2; exit 1; \
	fi
	$(RELEASE_BUILD) -derivedDataPath .agent/release-archive -archivePath "$(RELEASE_ARCHIVE)" archive
	xcrun swift tools/ReleaseCheck/main.swift "$(ARCHIVED_APP)"
	cmp "$(RELEASE_APP)/LexvaneVocabulary.index" "$(ARCHIVED_APP)/LexvaneVocabulary.index"
