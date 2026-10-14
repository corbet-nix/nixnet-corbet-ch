// SPDX-License-Identifier: MIT OR Apache-2.0
// Test-only stand-in for the step of Cilium's IPsec datapath that matters to nixnet.qos
// (bpf/lib/ipsec.h, ipsec_maybe_redirect_to_encrypt in Cilium v1.20.2): a tc program on the
// uplink's egress marks a cleartext VXLAN packet for encryption, points its Ethernet
// destination at cilium_net and calls bpf_redirect(cilium_net, BPF_F_INGRESS). The kernel then
// injects the packet into cilium_net's receive path through dev_forward_skb_nomtu, which is
// where the real datapath loses its skb->priority.
//
// Everything Cilium-specific beyond that (identities, node ids and SPIs in the mark, policy
// lookups, maps, tcx attachment) is deliberately absent. The constants arrive as -D flags from
// the Nix expression so that the fixture names its devices in one place.
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/in.h>
#include <linux/ip.h>
#include <linux/pkt_cls.h>
#include <linux/udp.h>
#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>

SEC("tc")
int to_netdev(struct __sk_buff *skb)
{
	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;
	struct ethhdr *eth = data;
	struct iphdr *ip;
	struct udphdr *udp;
	const unsigned char mac[ETH_ALEN] = { NET_MAC };

	if ((void *)(eth + 1) > data_end || eth->h_proto != bpf_htons(ETH_P_IP))
		return TC_ACT_OK;
	ip = (void *)(eth + 1);
	if ((void *)(ip + 1) > data_end || ip->protocol != IPPROTO_UDP || ip->ihl != 5)
		return TC_ACT_OK;
	udp = (void *)(ip + 1);
	if ((void *)(udp + 1) > data_end || udp->dest != bpf_htons(VXLAN_PORT))
		return TC_ACT_OK;

	/* The mark is what the XFRM output policy selects on; it is kept by the redirect. */
	skb->mark = ENCRYPT_MARK;
	if (bpf_skb_store_bytes(skb, 0, mac, ETH_ALEN, 0) < 0)
		return TC_ACT_SHOT;
	return bpf_redirect(NET_IFINDEX, BPF_F_INGRESS);
}

/* The string the kernel checks before it lets a program call GPL-only helpers. */
char _license[] SEC("license") = "Dual MIT/GPL";
