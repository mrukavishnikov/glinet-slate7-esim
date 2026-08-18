#!/bin/sh
# Installs the eSIM panel on a GL.iNet Slate 7 (GL-BE3600). RUN THIS ON THE ROUTER.
# esim-shim and esim-shim.conf must already be copied over (see README).
set -e

opkg update
opkg install gl-sdk4-ui-esim

# The menu entry is gated on the esim_support hardware flag, which the Slate 7 RPC
# never reports. Rewrite the file whole: patching it with sed leaves a trailing comma.
cat > /usr/share/oui/menu.d/esim.json <<'JSON'
{
  "index": 104,
  "view": "esim",
  "level": 2,
  "parent": "applications",
  "parent_icon": "application",
  "parent_index": 50,
  "show_mode": [
    "router"
  ]
}
JSON
jsonfilter -i /usr/share/oui/menu.d/esim.json -e '@.view' >/dev/null

# lpac downloads profiles. Package is aarch64_cortex-a53, the router calls itself
# ..._neon-vfpv4 - binary-compatible, only the arch string differs.
if [ ! -x /usr/lib/lpac ]; then
    grep -q 'aarch64_cortex-a53 ' /etc/opkg.conf || echo 'arch aarch64_cortex-a53 5' >> /etc/opkg.conf
    wget -q -O /tmp/lpac.ipk https://downloads.openwrt.org/releases/24.10.0/packages/aarch64_cortex-a53/packages/lpac_2.1.0-r1_aarch64_cortex-a53.ipk
    rm -rf /tmp/lpacx && mkdir /tmp/lpacx && cd /tmp/lpacx
    tar xzf /tmp/lpac.ipk && tar xzf data.tar.gz
    cp -a usr/bin/lpac /usr/bin/lpac
    cp -a usr/lib/lpac /usr/lib/
    cp -a etc/config/lpac /etc/config/lpac
    chmod +x /usr/bin/lpac
fi
uci set lpac.global.apdu_backend='at'
uci commit lpac

chmod +x /www/cgi-bin/esim-shim
sh /www/cgi-bin/esim-shim selftest

nginx -t
/etc/init.d/nginx restart
echo "Done. APPLICATIONS -> eSIM Management (hard-refresh the page with Ctrl+Shift+R)"
