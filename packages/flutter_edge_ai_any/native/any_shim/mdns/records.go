package mdns

import (
	"crypto/sha256"
	"encoding/hex"
	"net"
	"strings"

	"github.com/miekg/dns"
)

const (
	cacheFlush = 1 << 15 // rrclass top bit on unique records (RFC 6762 §10.2)
	unicastQU  = 1 << 15 // qclass top bit: unicast response requested (§5.4)
)

// serviceFQDN turns "_any._tcp" into "_any._tcp.local.".
func serviceFQDN(serviceType string) string {
	s := strings.TrimSuffix(serviceType, ".")
	s = strings.TrimSuffix(s, ".local")
	return s + ".local."
}

// instanceFQDN is "<peerId>.<service>.local.".
func instanceFQDN(peerId, serviceType string) string {
	return escapeLabel(peerId) + "." + serviceFQDN(serviceType)
}

// HostFQDN is the A-record owner and the SRV target: "any-<16 hex of
// sha256(peerId)>.local.". One name per peer, so two peers on one device
// never claim the same host name.
func HostFQDN(peerId string) string {
	h := sha256.Sum256([]byte(peerId))
	return "any-" + hex.EncodeToString(h[:8]) + ".local."
}

func escapeLabel(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r == '.' || r == '\\' {
			b.WriteByte('\\')
		}
		b.WriteRune(r)
	}
	return b.String()
}

// firstLabel returns the unescaped first label of a name.
func firstLabel(name string) string {
	labels := dns.SplitDomainName(name)
	if len(labels) == 0 {
		return ""
	}
	l := labels[0]
	if !strings.Contains(l, `\`) {
		return l
	}
	var b strings.Builder
	for i := 0; i < len(l); i++ {
		if l[i] == '\\' && i+1 < len(l) {
			i++
		}
		b.WriteByte(l[i])
	}
	return b.String()
}

// service is what one peer announces.
type service struct {
	peerId   string
	svc      string // "_any._tcp.local."
	instance string // "<peerId>._any._tcp.local."
	host     string // "any-<hash>.local."
	port     int
}

func newService(peerId, serviceType string, port int) service {
	return service{
		peerId:   peerId,
		svc:      serviceFQDN(serviceType),
		instance: instanceFQDN(peerId, serviceType),
		host:     HostFQDN(peerId),
		port:     port,
	}
}

func hdr(name string, t uint16, unique bool, ttl uint32) dns.RR_Header {
	class := uint16(dns.ClassINET)
	if unique {
		class |= cacheFlush
	}
	return dns.RR_Header{Name: name, Rrtype: t, Class: class, Ttl: ttl}
}

func (s service) ptr(ttl uint32) dns.RR {
	return &dns.PTR{Hdr: hdr(s.svc, dns.TypePTR, false, ttl), Ptr: s.instance}
}

func (s service) srv(ttl uint32) dns.RR {
	return &dns.SRV{Hdr: hdr(s.instance, dns.TypeSRV, true, ttl), Port: uint16(s.port), Target: s.host}
}

func (s service) txt(ttl uint32) dns.RR {
	return &dns.TXT{Hdr: hdr(s.instance, dns.TypeTXT, true, ttl), Txt: []string{""}}
}

func (s service) a(ips []net.IP, ttl uint32) []dns.RR {
	var out []dns.RR
	for _, ip := range ips {
		if ip4 := ip.To4(); ip4 != nil {
			out = append(out, &dns.A{Hdr: hdr(s.host, dns.TypeA, true, ttl), A: ip4})
		}
	}
	return out
}

// all is the full record set for one interface's addresses.
func (s service) all(ips []net.IP, ttl uint32) []dns.RR {
	return append([]dns.RR{s.ptr(ttl), s.srv(ttl), s.txt(ttl)}, s.a(ips, ttl)...)
}

// response builds an mDNS response (id 0, authoritative, no questions).
func response(answers, extra []dns.RR) ([]byte, error) {
	m := &dns.Msg{}
	m.Response = true
	m.Authoritative = true
	m.Answer = answers
	m.Extra = extra
	return m.Pack()
}

// query builds a QM query (multicast answer asked) with the given id for
// one name and type. Never QU: from port 5353 a unicast answer would reach
// whichever socket on this device shares the port, not necessarily ours.
func query(id uint16, name string, t uint16) ([]byte, error) {
	m := &dns.Msg{}
	m.Id = id
	m.Question = []dns.Question{{Name: name, Qtype: t, Qclass: dns.ClassINET}}
	return m.Pack()
}

func sameName(a, b string) bool { return strings.EqualFold(dns.Fqdn(a), dns.Fqdn(b)) }
