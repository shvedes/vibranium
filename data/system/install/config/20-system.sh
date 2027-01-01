#!/bin/bash

helpers::log::info "Configuring system"

# Remove retired Spotify/Discord hooks only when they still match the files
# Vibranium shipped, so reinstall cleans older machines without touching edits.
remove_retired_hook() {
  local path=$1 hash sha
  [[ -f "$path" ]] || return 0
  sha="$(sha256sum -- "$path" | cut -d' ' -f1)" || return 0
  shift
  for hash in "$@"; do
    if [[ "$sha" == "$hash" ]]; then
      helpers::remove "$path"
      return 0
    fi
  done
}
remove_retired_hook /etc/pacman.d/hooks/70-spotify.hook \
  0297a5102d6ac0a00785c2a70b7fe955b310f02b95ada953b2a01fdf25963f08 \
  60f0f38965e64f2d9536893b19c93540d0771b2d83ae04e9499b43eddb8d93f0
remove_retired_hook /etc/pacman.d/hooks/80-spotify.hook \
  bbf294b3a7ed37131e3c44c871ccdbe40bd0b83319f1dc6f48709815d0e8bd91 \
  1c7444571be86b26f7f515525facd4424996c63a07ee9f7e988ead09d35df745 \
  62b9c11b33cf40cce26ca5b232486aa8f9f0a5e694f1308425be9859b166d548 \
  35eb89435166c03b864f876d1c2d248f85196487ceedfffa6f30602b86662dbc \
  18dcaf93b76bf6b30cbf5e19b01f423bc17b9f6a7b49e5a59e5f3f7a1b40902e
remove_retired_hook /etc/pacman.d/hooks/80-discord.hook \
  3cb922613eabff6b0a98e9bda179705c77d6f53072ebeaca5b8ccd51ba401dde \
  93624ab9be3e95d2bc26c4dd7d665375426de6b5bbc073c5e0b9af42627bfcfb \
  d5560e230fb9ac9e282e6fddf89dee2889df17ba817fd12b13629b7d036995ac \
  f63cea36647e71d72ac0d99955c31c54951b581f48e531e8a2fc56c660b59f7f \
  9ac4336b0c4cff2f3d576ac5c6d3cf8a25722a69a958e1c4f15c8432137e4693 \
  0f545faafdfb1b5dcb32fda636f837b14106fcb921308b39ab0ad5a97442434b

if [[ "${VB_INSTALL_MODE:-checkout}" != package ]]; then
	for entry in "$VIBRANIUM"/data/system/extras/etc/*; do
		if ! [[ -e "$entry" ]]; then
			continue
		fi

		helpers::copy "$entry" "/etc/${entry##*/}"
	done
fi

helpers::write_file /etc/polkit-1/rules.d/50-vb-udisks2.rules << EOF2
// vim:ft=javascript
// This file was created by Vibranium install scripts.
// ///////////////////////////////////////////////////
//
// Mount internal drivers without sudo prompt.
// Source: https://forum.manjaro.org/t/stable-update-2024-01-13-kernels-systemd-qt5-mesa-dbus-firefox-thunderbird/155007/123

polkit.addRule(function(action, subject) {
    if (action.id.indexOf("org.freedesktop.udisks2.") == 0 && subject.isInGroup("wheel")) {
        return polkit.Result.YES;
    }
});
EOF2

if [[ "${VB_INSTALL_MODE:-checkout}" != package ]]; then
	for entry in "$VIBRANIUM"/data/system/extras/usr/local/bin/*; do
		if ! [[ -e "$entry" ]]; then
			continue
		fi
		dest="/usr/local/bin/${entry##*/}"
		helpers::copy "$entry" "$dest"
	done

	polkit_rule="$VIBRANIUM/data/system/extras/usr/share/polkit-1/actions/io.github.shvedes.vibranium.su-bridge.policy"
	helpers::copy "$polkit_rule" "/usr/share/polkit-1/actions/"

	# udev and other filesystem-mirrored helpers under data/system/extras/usr.
	for tree in share lib; do
		src_root="$VIBRANIUM/data/system/extras/usr/$tree"
		[[ -d "$src_root" ]] || continue
		while IFS= read -r -d '' entry; do
			rel="${entry#"$src_root"/}"
			helpers::copy "$entry" "/usr/$tree/$rel"
		done < <(find "$src_root" -type f -print0 | LC_ALL=C sort -z)
	done
fi
