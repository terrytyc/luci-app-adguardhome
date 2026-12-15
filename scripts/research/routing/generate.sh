#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Invoke only in the throwaway OpenWrt root created by run.sh.
set -eu
[ -f /tmp/.agh-routing-fixture ] || exit 1
profile=${1:-direct}
mkdir -p /etc/passwall/rules /tmp/log /var/lock /tmp/etc
echo list.example.org >/etc/passwall/rules/direct_host
echo other.example.org >/etc/passwall/rules/proxy_host
echo other.example.org >/usr/share/passwall/rules/gfwlist
echo china.example.org >/usr/share/passwall/rules/chnlist
render_core() {
  lua "/usr/lib/lua/luci/$name/util_xray.lua" gen_config '{"flag":"global","node":"split","dns_listen_port":"1153","dns_cache":"0","direct_dns_udp_server":"127.0.0.1","direct_dns_query_strategy":"UseIP","remote_dns_query_strategy":"UseIP","remote_dns_udp_server":"127.0.0.2","remote_dns_udp_port":"15453","loglevel":"warning",'"$extras"'}' >"$dir/$1.json"
}
for name in passwall passwall2; do
  dir=/tmp/$name
  mkdir -p "$dir/d" "/tmp/etc/${name}_tmp" "/tmp/etc/$name"
  cat >"/etc/config/$name" <<'UCI'
config global
    option enabled '1'
    option node 'split'
    option tcp_node 'split'

config global_xray

config global_rules
    option enable_geoview '0'

config nodes 'split'
    option type 'Xray'
    option protocol '_shunt'
    option remarks 'split'
    option default_node '_direct'
    option Defined_Direct '_direct'
    option Proxy 'socksnode'

config nodes 'socksnode'
    option type 'Xray'
    option protocol 'socks'
    option remarks 'socks'
    option address '127.0.0.1'
    option port '1080'

config nodes 'bootstrap'
    option type 'Xray'
    option protocol 'socks'
    option remarks 'bootstrap'
    option address 'node.example.org'
    option port '1080'

config shunt_rules 'Defined_Direct'
    option remarks 'Defined_Direct'
    option domain_list 'domain:defined.example.org'
    option network 'tcp,udp'

config shunt_rules 'Proxy'
    option remarks 'Proxy'
    option domain_list 'domain:proxy.example.org'
    option network 'tcp,udp'
UCI
  if [ "$profile" = remote ]; then
     uci set "$name.split.default_node=socksnode"
     uci commit "$name"
  elif [ "$profile" = fake ]; then
     uci set "$name.split.fakedns=1"
     uci set "$name.split.Proxy_fakedns=1"
     uci commit "$name"
  fi
  : > "$dir/front.conf"
  helper=/usr/share/$name/helper_dnsmasq.lua
  if [ "$name" = passwall ]; then
     lua "$helper" add_rule -FLAG default -TMP_DNSMASQ_PATH "$dir/d" -DNSMASQ_CONF_FILE "$dir/front.conf" \
      -DEFAULT_DNS 127.0.0.1#15353 -LOCAL_DNS 127.0.0.1#15353 -TUN_DNS 127.0.0.1#1153 \
      -USE_DEFAULT_DNS remote -CHINADNS_DNS 0 -USE_DIRECT_LIST 1 -USE_PROXY_LIST 1 -USE_BLOCK_LIST 0 -USE_GFW_LIST 0 -CHN_LIST direct -NODE split -DEFAULT_PROXY_MODE proxy -NO_PROXY_IPV6 0 -NO_LOGIC_LOG 1 -NFTFLAG 1
     extras='"run_in_global":"1","direct_dns_port":"15353","use_proxy_list":"1","use_gfw_list":"0","chn_list":"direct"'
  else
     lua "$helper" add_rule '{"FLAG":"default","TMP_DNSMASQ_PATH":"/tmp/passwall2/d","DNSMASQ_CONF_FILE":"/tmp/passwall2/front.conf","DEFAULT_DNS":"127.0.0.1#15353","LOCAL_DNS":"127.0.0.1#15353","TUN_DNS":"127.0.0.1#1153","NFTFLAG":"1"}'
     extras='"direct_dns_udp_port":"15353","remote_dns_detour":"direct"'
  fi
  if [ "$profile" = fixed ]; then
      extras=$extras',"remote_dns_client_ip":"198.51.100.203"'
  elif [ "$profile" = fake ]; then
      extras=$extras',"redir_port":"12345","tcp_proxy_way":"redirect"'
  fi
  render_core core
  if [ "$profile" = sets ]; then
      grep -hv '^conf-dir=' "$dir/front.conf" "$dir"/d/* >"$dir/run.conf"
      if [ "$name" = passwall2 ]; then
          uci set passwall2.split.write_ipset_direct=1
          uci commit passwall2
          extras='"direct_dns_udp_port":"15331","remote_dns_detour":"direct","direct_nftset":"4#inet#passwall2#psw2_split_white,6#inet#passwall2#psw2_split_white6"'
          render_core white
      fi
  else
      grep -hvE "^(conf-dir|nftset|ipset)=" "$dir/front.conf" "$dir"/d/* >"$dir/run.conf"
  fi
done
