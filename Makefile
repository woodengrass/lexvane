SHELL := /bin/bash
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer

XCODEBUILD := xcodebuild -scheme Lexvane -derivedDataPath .agent/build CODE_SIGNING_ALLOWED=NO
TOOLS := CurrentRecheck QuestionQualityAudit QuestionRevision ReviewDisambiguate WritingExclusion ContentKit/Migrations

# Swift Testing can report zero after a successful XCTest run.
XCTEST := awk '{ print } /^[[:space:]]*Executed [1-9][0-9]* tests?([ ,]|$$)/ { ran=1 } \
	END { if (!ran) { print "Missing nonzero XCTest summary" > "/dev/stderr"; exit 1 } }'

.PHONY: check check-reports
check: check-reports
	set -eo pipefail; \
	if [[ -z "$$UDID" ]]; then \
		UDID=$$(xcrun simctl list devices available | awk '\
			/^-- / { ios = ($$2 == "iOS" && $$3+0 >= 18) } \
			ios && $$1 == "iPhone" && !id { id=$$(NF-1); gsub(/[()]/, "", id) } \
			END { print id }'); \
	fi; \
	$(XCODEBUILD) -configuration Debug -destination "platform=iOS Simulator,id=$${UDID:?No available iOS 18+ iPhone simulator}" \
		-parallel-testing-enabled NO test 2>&1 | $(XCTEST)
	$(XCODEBUILD) -configuration Release -destination 'generic/platform=iOS Simulator' build
	set -o pipefail; xcrun swift test --package-path tools/ContentKit 2>&1 | $(XCTEST)
	set -o pipefail; xcrun swift test --package-path tools/ProvenanceRepair 2>&1 | $(XCTEST)
	set -e; for tool in $(TOOLS); do \
		echo "Building tools/$$tool"; \
		xcrun swift build --package-path "tools/$$tool"; \
	done

check-reports:
	set -o pipefail; npm --prefix services/reports test | awk '{ print } /^# pass [1-9][0-9]*$$/ { ran=1 } \
		END { if (!ran) { print "No passing Worker tests" > "/dev/stderr"; exit 1 } }'
