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
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static atomic_int bound, refused;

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
        if (strcmp(names + table[symbol].n_un.n_strx, "_bind")) continue;
        vm_size_t page = (vm_size_t)getpagesize();
        vm_address_t start = (vm_address_t)&slots[n] & ~(page - 1);
        if (vm_protect(mach_task_self(), start, page, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
          continue;
        slots[n] = (void *)scoped_bind;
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
