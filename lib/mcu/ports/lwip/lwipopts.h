/* lwIP for the qnnt microcontroller node: the comparison stack beside qnnet.
 *
 * NO_SYS with the raw (callback) API, IPv4 only, DHCP, Ethernet. Sized to match qnnet's
 * leaf configuration so the two can be compared fairly: eight TCP connections, about 4 KiB
 * of send buffer each, Nagle off (set per connection by the port), software checksums.
 */
#ifndef QNNT_LWIPOPTS_H
#define QNNT_LWIPOPTS_H

#define NO_SYS                      1
#define SYS_LIGHTWEIGHT_PROT        0
#define LWIP_TIMERS                 1
#define LWIP_SOCKET                 0
#define LWIP_NETCONN                0

#define LWIP_IPV4                   1
#define LWIP_IPV6                   0
#define LWIP_ARP                    1
#define LWIP_ETHERNET               1
#define LWIP_ICMP                   1
#define LWIP_TCP                    1
#define LWIP_UDP                    1
#define LWIP_DHCP                   1
#define LWIP_DHCP_DOES_ACD_CHECK    0
#define LWIP_ACD                    0
#define LWIP_AUTOIP                 0
#define LWIP_DNS                    0
#define LWIP_IGMP                   0
#define LWIP_RAW                    0
#define IP_REASSEMBLY               0
#define IP_FRAG                     0

#define MEM_ALIGNMENT               4
#define MEM_SIZE                    (24 * 1024)
#define MEMP_NUM_PBUF               16
#define MEMP_NUM_TCP_PCB            8
#define MEMP_NUM_TCP_PCB_LISTEN     4
#define MEMP_NUM_TCP_SEG            32
#define PBUF_POOL_SIZE              16
#define PBUF_POOL_BUFSIZE           1536

#define TCP_MSS                     1460
#define TCP_WND                     (4 * TCP_MSS)
#define TCP_SND_BUF                 (3 * TCP_MSS)
#define TCP_SND_QUEUELEN            ((4 * (TCP_SND_BUF) + (TCP_MSS - 1)) / (TCP_MSS))
#define LWIP_TCP_KEEPALIVE          1

#define LWIP_STATS                  0
#define LWIP_NETIF_STATUS_CALLBACK  0
#define LWIP_NETIF_LINK_CALLBACK    0

#define LWIP_RAND()                 qnnt_lwip_rand()
unsigned int qnnt_lwip_rand(void);

#endif
