SHELL := /bin/bash
MEDIA_IMAGE := youtube-media
SPIKE_VIDEO ?= jNQXAC9IVRw

.PHONY: up down logs test test-ios ios-project smoke upgrade-ytdlp rollback-ytdlp versions media-image spike

up:            ## Build and start the server and the PO-token provider
	docker compose up -d --build

down:
	docker compose down

logs:
	docker compose logs -f --tail=100

test:          ## Server unit tests (needs a local JDK 21)
	cd server && ./gradlew test

test-ios:      ## App logic tests; runs on macOS without Xcode
	cd ios/YTKit && swift test

ios-project:   ## Generate ios/iPipe.xcodeproj (needs xcodegen and ios/Config/Secrets.xcconfig)
	cd ios && xcodegen

smoke:         ## End-to-end check against the running server: prepare a video, fetch playlist and a segment
	./scripts/smoke.sh

upgrade-ytdlp: ## Bump yt-dlp + bgutil to the latest releases, rebuild, restart, smoke test
	./scripts/upgrade-ytdlp.sh

rollback-ytdlp: ## Restore the committed pins and rebuild
	git checkout -- server/ytdlp/requirements.txt
	./scripts/upgrade-ytdlp.sh --sync-only

versions:      ## Show pinned and running versions
	@cat server/ytdlp/requirements.txt | grep ==
	@grep BGUTIL_TAG .env 2>/dev/null || true
	@docker compose exec server yt-dlp --version 2>/dev/null || true

media-image:
	docker build --target media -t $(MEDIA_IMAGE) server

spike: media-image ## Milestone 0 pipeline proof; output in ./spike-out/<videoId>/
	docker compose up -d pot-provider
	docker run --rm --network youtube_default \
		-v "$(CURDIR)/scripts:/scripts:ro" -v "$(CURDIR)/spike-out:/out" \
		$(MEDIA_IMAGE) bash /scripts/spike-hls.sh $(SPIKE_VIDEO) /out
