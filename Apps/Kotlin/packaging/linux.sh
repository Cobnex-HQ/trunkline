#!/bin/sh
set -eu
cd "$(dirname "$0")"
dest=../desktop/build/distributions
root=$(mktemp -d)
mkdir -p "$root/DEBIAN" "$root/opt/trunkline" "$root/usr/share/applications" "$root/usr/bin" "$dest"
cp -R ../desktop/build/install/Trunkline/. "$root/opt/trunkline/"
cp virtual-desktop "$root/opt/trunkline/bin/"
# Gradle may copy private cache modes. Installed runtime libraries must be readable by desktop users.
chmod 644 "$root/opt/trunkline/lib/"*.jar
chmod 755 "$root/opt/trunkline" "$root/opt/trunkline/lib" "$root/opt/trunkline/bin"
chmod 755 "$root" "$root/DEBIAN" "$root/opt/trunkline/bin/"*
ln -s /opt/trunkline/bin/Trunkline "$root/usr/bin/trunkline"
printf '#!/bin/sh\nexec /opt/trunkline/bin/virtual-desktop "$@"\n' > "$root/usr/bin/trunkline-virtual"
chmod 755 "$root/usr/bin/trunkline-virtual"
cat > "$root/DEBIAN/control" <<'CONTROL'
Package: trunkline
Version: 0.2.0
Architecture: all
Maintainer: Trunkline contributors
Depends: default-jre (>= 2:1.17) | openjdk-21-jre | openjdk-17-jre
Suggests: xserver-xephyr, xauth, x11-utils, xfwm4, xfce4-panel, dbus
Description: Trunkline remote desktop viewer and attended sharing
CONTROL
cat > "$root/usr/share/applications/trunkline.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Trunkline
Exec=/usr/bin/trunkline
Categories=Network;RemoteAccess;
Terminal=false
DESKTOP
dpkg-deb --root-owner-group --build "$root" "$dest/trunkline_0.2.0_all.deb"
