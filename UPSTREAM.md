# Provenance

PhotoWeft is an independent fork of [emerysilb/immibridge](https://github.com/emerysilb/immibridge), based on upstream commit `e88ec93`. Upstream Git history, authorship and the original MIT copyright notice are preserved.

The initial PhotoWeft commit imports reviewed source, synthetic tests and public documentation from a locally tested development branch. Private installation reports and local development history were intentionally not imported.

The downstream adds checksum association, guarded Apple Photos → Immich trash/restore, persistent request journalling, GUI/CLI controls, resource classification and bilingual UI. New media upload normally stays with official Immich clients. There is no reverse Photos write path.

Upstream ImmiBridge and Immich do not endorse or maintain this downstream. Their release packages, signing keys and updater feeds must not be used for PhotoWeft distribution. The inherited appcast automation is disabled here.

Small general fixes are submitted separately to ImmiBridge without coupling them to downstream deletion behavior. Preserve this attribution and LICENSE in redistributions.
