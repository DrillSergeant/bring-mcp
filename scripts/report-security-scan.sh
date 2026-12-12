#!/usr/bin/env bash
# Report the result of the daily security run as an issue in this repo.
# Issues are found by the label security-scan, never by title. Issues with
# the label security-event (runtime reports) are never touched.
#
# Environment:
#   RESULT        result of the checks job (success, failure, cancelled, ...)
#   FAILED_PYTHON ids of failed steps in the python job (may be empty)
#   FAILED_IMAGE  ids of failed steps in the image job (may be empty)
#   IMAGE_REF     scanned published image as "tag -> digest" (may be empty)
#   RUN_URL       link to the workflow run
#   SHA           checked commit
#   GH_TOKEN, GH_REPO for gh
set -euo pipefail

label="security-scan"

gh label create "$label" --color d73a4a \
	--description "Finding or failure of the daily security run" --force >/dev/null

open_issue="$(gh issue list --state open --label "$label" \
	--search "-label:security-event" --json number --jq 'map(.number) | min // empty')"

if [[ "$RESULT" == "success" ]]; then
	if [[ -n "$open_issue" ]]; then
		gh issue close "$open_issue" --comment "Täglicher Sicherheitslauf auf \`main\` wieder ohne Befund ($SHA). Lauf: $RUN_URL"
		echo "closed issue #$open_issue"
	else
		echo "clean run, no open issue"
	fi
	exit 0
fi

# resolve-image fails when the published image is missing or not reachable;
# then nothing was scanned and the report says so explicitly.
image_note=""
if [[ ",${FAILED_IMAGE// /}," == *",resolve-image,"* ]]; then
	image_note="

Kein veröffentlichtes Image gefunden oder abrufbar (Schritt \`resolve-image\`); das Image wurde nicht geprüft. Details im Lauf."
fi

body="$(
	cat <<MSG
Der tägliche Sicherheitslauf auf \`main\` ist nicht sauber durchgelaufen (Ergebnis: \`$RESULT\`).$image_note

- Fehlgeschlagene Schritte (python): ${FAILED_PYTHON:-keine}
- Fehlgeschlagene Schritte (image): ${FAILED_IMAGE:-keine}
- Geprüftes Image: ${IMAGE_REF:-keines}
- Commit: $SHA
- Lauf: $RUN_URL
MSG
)"

if [[ -n "$open_issue" ]]; then
	gh issue comment "$open_issue" --body "$body"
	echo "commented on issue #$open_issue"
else
	gh issue create --title "Täglicher Sicherheitslauf: Handlungsbedarf" \
		--label "$label" --body "$body"
fi
