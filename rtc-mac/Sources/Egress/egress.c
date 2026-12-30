#include "egress.h"

#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <net/if.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/socket.h>
#include <unistd.h>

static atomic_int bound, refused;

// Opening the way. See egress.h.
enum { TARGETS = 8, SOCKETS = 32, PAUSE_MS = 3000 };
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_int waiting, opened, shortened, heard;
static struct { in_addr_t ip; in_port_t port; int open; } targets[TARGETS];
static struct { int fd; in_port_t port; } sockets[SOCKETS];
static int target_count, socket_count, reach = 5;
static int64_t limit;

static int64_t now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

// With the lock held. One datagram that ends a few routers away.
static ssize_t near(int fd, const void *data, size_t size, int flags, const struct sockaddr *to, socklen_t length) {
  int old = 64, saved;
  socklen_t n = sizeof old;
  getsockopt(fd, IPPROTO_IP, IP_TTL, &old, &n);
  setsockopt(fd, IPPROTO_IP, IP_TTL, &reach, sizeof reach);
  ssize_t result = sendto(fd, data, size, flags, to, length);
  saved = errno;
  setsockopt(fd, IPPROTO_IP, IP_TTL, &old, sizeof old);
  errno = saved;
  return result;
}

// With the lock held.
static void let_go(int i) {
  if (!targets[i].open) return;
  targets[i].open = 0;
  atomic_fetch_sub(&waiting, 1);
}

static ssize_t staged_sendto(int fd, const void *data, size_t size, int flags, const struct sockaddr *to,
                             socklen_t length) {
  if (!atomic_load(&waiting) || !to || to->sa_family != AF_INET || length < sizeof(struct sockaddr_in))
    return sendto(fd, data, size, flags, to, length);
  in_addr_t ip = ((const struct sockaddr_in *)to)->sin_addr.s_addr;
  pthread_mutex_lock(&lock);
  int held = 0;
  if (now_ms() >= limit)
    for (int i = 0; i < target_count; i++) let_go(i);
  for (int i = 0; i < target_count; i++) held |= targets[i].open && targets[i].ip == ip;
  ssize_t result = held ? near(fd, data, size, flags, to, length) : sendto(fd, data, size, flags, to, length);
  if (held) atomic_fetch_add(&shortened, 1);
  int saved = errno;
  pthread_mutex_unlock(&lock);
  errno = saved;
  return result;
}

static ssize_t noticed_recvmsg(int fd, struct msghdr *message, int flags) {
  ssize_t result = recvmsg(fd, message, flags);
  if (result <= 0 || !atomic_load(&waiting) || !message || !message->msg_name ||
      message->msg_namelen < sizeof(struct sockaddr_in) ||
      ((const struct sockaddr *)message->msg_name)->sa_family != AF_INET)
    return result;
  in_addr_t ip = ((const struct sockaddr_in *)message->msg_name)->sin_addr.s_addr;
  int saved = errno;
  pthread_mutex_lock(&lock);
  for (int i = 0; i < target_count; i++)
    if (targets[i].open && targets[i].ip == ip) {
      let_go(i);
      atomic_fetch_add(&heard, 1);
    }
  pthread_mutex_unlock(&lock);
  errno = saved;
  return result;
}

// With the lock held. A STUN indication: routers see ordinary traffic, and nobody has to answer it.
static void open_way(int s, int t) {
  struct sockaddr_in to = {.sin_len = sizeof to, .sin_family = AF_INET, .sin_port = targets[t].port}, mine = {0};
  to.sin_addr.s_addr = targets[t].ip;
  socklen_t size = sizeof mine;
  if (getsockname(sockets[s].fd, (struct sockaddr *)&mine, &size) != 0 || mine.sin_family != AF_INET ||
      mine.sin_port != sockets[s].port)
    return;  // closed, or the number now belongs to something else
  unsigned char packet[20] = {0x00, 0x11, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42};
  arc4random_buf(packet + 8, 12);
  for (int i = 0; i < 2; i++)
    if (near(sockets[s].fd, packet, sizeof packet, 0, (struct sockaddr *)&to, sizeof to) > 0)
      atomic_fetch_add(&opened, 1);
}

// Finds the interface that owns an address. Returns its index, or 0.
static unsigned owner(const struct sockaddr *address, unsigned *flags) {
  struct ifaddrs *list = NULL;
  unsigned index = 0;
  if (getifaddrs(&list) != 0) return 0;
  for (struct ifaddrs *i = list; i && !index; i = i->ifa_next) {
    if (!i->ifa_addr || i->ifa_addr->sa_family != address->sa_family) continue;
    int same = address->sa_family == AF_INET
        ? ((const struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr ==
              ((const struct sockaddr_in *)address)->sin_addr.s_addr
        : !memcmp(&((const struct sockaddr_in6 *)i->ifa_addr)->sin6_addr,
                  &((const struct sockaddr_in6 *)address)->sin6_addr, sizeof(struct in6_addr));
    if (!same) continue;
    index = if_nametoindex(i->ifa_name);
    *flags = i->ifa_flags;
  }
  freeifaddrs(list);
  return index;
}

static int scoped_bind(int fd, const struct sockaddr *address, socklen_t length) {
  int result = bind(fd, address, length);
  if (result != 0 || !address) return result;
  int saved = errno, type = 0;
  socklen_t size = sizeof type;
  int v4 = address->sa_family == AF_INET && length >= sizeof(struct sockaddr_in);
  int v6 = address->sa_family == AF_INET6 && length >= sizeof(struct sockaddr_in6);
  if ((v4 || v6) && getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0 && type == SOCK_DGRAM) {
    unsigned flags = 0, index = owner(address, &flags);
    if (index && !(flags & (IFF_LOOPBACK | IFF_POINTOPOINT))) {
      int set = v4 ? setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, sizeof index)
                   : setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, sizeof index);
      atomic_fetch_add(set == 0 ? &bound : &refused, 1);
      if (v4) {
        pthread_mutex_lock(&lock);
        struct sockaddr_in mine = {0};
        socklen_t n = sizeof mine;
        if (socket_count < SOCKETS && getsockname(fd, (struct sockaddr *)&mine, &n) == 0) {
          sockets[socket_count].fd = fd;
          sockets[socket_count++].port = mine.sin_port;
          for (int t = 0; t < target_count; t++)
            if (targets[t].open) open_way(socket_count - 1, t);
        }
        pthread_mutex_unlock(&lock);
      }
    }
  }
  errno = saved;
  return result;
}

static int patch(const struct mach_header_64 *header, intptr_t slide) {
  const struct segment_command_64 *link = NULL;
  const struct symtab_command *symbols = NULL;
  const struct dysymtab_command *dynamic = NULL;
  const char *at = (const char *)(header + 1);
  for (uint32_t i = 0; i < header->ncmds; i++, at += ((const struct load_command *)at)->cmdsize) {
    const struct load_command *command = (const struct load_command *)at;
    if (command->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)at)->segname, SEG_LINKEDIT))
      link = (const struct segment_command_64 *)at;
    else if (command->cmd == LC_SYMTAB) symbols = (const struct symtab_command *)at;
    else if (command->cmd == LC_DYSYMTAB) dynamic = (const struct dysymtab_command *)at;
  }
  if (!link || !symbols || !dynamic) return 0;
  uintptr_t base = (uintptr_t)slide + link->vmaddr - link->fileoff;
  const struct nlist_64 *table = (const struct nlist_64 *)(base + symbols->symoff);
  const char *names = (const char *)(base + symbols->stroff);
  const uint32_t *indirect = (const uint32_t *)(base + dynamic->indirectsymoff);
  int count = 0;
  at = (const char *)(header + 1);
  for (uint32_t i = 0; i < header->ncmds; i++, at += ((const struct load_command *)at)->cmdsize) {
    const struct segment_command_64 *segment = (const struct segment_command_64 *)at;
    if (segment->cmd != LC_SEGMENT_64) continue;
    const struct section_64 *section = (const struct section_64 *)(segment + 1);
    for (uint32_t s = 0; s < segment->nsects; s++, section++) {
      uint32_t type = section->flags & SECTION_TYPE;
      if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS) continue;
      void **slots = (void **)((uintptr_t)slide + section->addr);
      for (uint64_t n = 0; n < section->size / sizeof(void *); n++) {
        uint32_t symbol = indirect[section->reserved1 + n];
        if (symbol & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS) || symbol >= symbols->nsyms) continue;
        const char *name = names + table[symbol].n_un.n_strx;
        void *mine = !strcmp(name, "_bind") ? (void *)scoped_bind
            : !strcmp(name, "_sendto") ? (void *)staged_sendto
            : !strcmp(name, "_recvmsg") ? (void *)noticed_recvmsg : NULL;
        if (!mine) continue;
        vm_size_t page = (vm_size_t)getpagesize();
        vm_address_t start = (vm_address_t)&slots[n] & ~(page - 1);
        if (vm_protect(mach_task_self(), start, page, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
          continue;
        slots[n] = mine;
        if (segment->flags & SG_READ_ONLY) vm_protect(mach_task_self(), start, page, 0, VM_PROT_READ);
        count++;
      }
    }
  }
  return count;
}

int desk_egress_install(const char *image) {
  size_t wanted = strlen(image);
  for (uint32_t i = 0; i < _dyld_image_count(); i++) {
    const char *name = _dyld_get_image_name(i);
    if (!name || strlen(name) < wanted || strcmp(name + strlen(name) - wanted, image)) continue;
    const struct mach_header *header = _dyld_get_image_header(i);
    if (header && header->magic == MH_MAGIC_64)
      return patch((const struct mach_header_64 *)header, _dyld_get_image_vmaddr_slide(i));
  }
  return 0;
}

int desk_egress_open(const char *address, int port, int hops) {
  struct in_addr ip;
  if (inet_pton(AF_INET, address, &ip) != 1 || port < 1 || port > 65535 || hops < 1 || hops > 64) return 0;
  pthread_mutex_lock(&lock);
  int at = -1;
  for (int i = 0; i < target_count; i++)
    if (targets[i].ip == ip.s_addr && targets[i].port == htons(port)) at = i;
  if (at < 0 && target_count < TARGETS) {
    at = target_count++;
    targets[at].ip = ip.s_addr;
    targets[at].port = htons(port);
    targets[at].open = 1;
    reach = hops;
    if (atomic_fetch_add(&waiting, 1) == 0) limit = now_ms() + PAUSE_MS;
    for (int s = 0; s < socket_count; s++) open_way(s, at);
  }
  pthread_mutex_unlock(&lock);
  return at >= 0;
}

void desk_egress_within(int ms) {
  pthread_mutex_lock(&lock);
  limit = now_ms() + ms;
  pthread_mutex_unlock(&lock);
}

int desk_egress_opened(void) { return atomic_load(&opened); }
int desk_egress_shortened(void) { return atomic_load(&shortened); }
int desk_egress_heard(void) { return atomic_load(&heard); }
int desk_egress_waiting(void) { return atomic_load(&waiting); }

int desk_egress_bound(void) { return atomic_load(&bound); }
int desk_egress_refused(void) { return atomic_load(&refused); }

int desk_egress_tunnel(void) {
  int fd = socket(AF_INET, SOCK_DGRAM, 0), answer = -1;
  if (fd < 0) return -1;
  // Connecting a UDP socket only looks up the route.
  struct sockaddr_in to = {.sin_len = sizeof to, .sin_family = AF_INET, .sin_port = htons(9)}, from = {0};
  to.sin_addr.s_addr = htonl(0x08080808);
  socklen_t size = sizeof from;
  unsigned flags = 0;
  if (connect(fd, (struct sockaddr *)&to, sizeof to) == 0 &&
      getsockname(fd, (struct sockaddr *)&from, &size) == 0 && owner((struct sockaddr *)&from, &flags))
    answer = (flags & IFF_POINTOPOINT) != 0;
  close(fd);
  return answer;
}
