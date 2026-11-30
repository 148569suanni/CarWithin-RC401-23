#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
work_dir="$(mktemp -d /private/tmp/carwithin-kove450rr.XXXXXX)"
trap 'rm -rf "$work_dir"' EXIT
swiftc -swift-version 5 \
  "$project_root/Sources/TDSCarKitCore/Localization.swift" \
  "$project_root/Sources/TDSCarKitCore/Binary.swift" \
  "$project_root/Sources/TDSCarKitCore/AnnexB.swift" \
  "$project_root/App/TailingSocket.swift" "$project_root/App/TailingProtocol.swift" \
  "$project_root/App/TailingDisplayProfile.swift" "$project_root/App/Zeeho62MediaSize.swift" \
  "$project_root/App/EryaProtocol.swift" "$project_root/App/EryaConnection.swift" \
  "$project_root/App/Kove450RRProtocol.swift" "$project_root/App/Kove450RRConnection.swift" \
  "$project_root/App/MotorcycleProfile.swift" \
  "$project_root/Tools/Kove450RRSmoke.swift" -o "$work_dir/kove-test"
"$work_dir/kove-test"
