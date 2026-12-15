package deskmesh

import "testing"

func TestParseInterfaces(t *testing.T) {
	got, err := parseInterfaces("wlan0 30 1500 up,multicast 192.168.1.23/24 fe80::1/64 2001:db8::5/64\n" +
		"lo 1 65536 up,loopback 127.0.0.1/8 ::1/128\n" +
		"rmnet_data0 12 1400 up,p2p 10.20.30.40/30 not-an-address 1.2.3.4/40\n" +
		"broken line\n" +
		"dummy0 x 1500 up 10.0.0.1/8\n" +
		"tun9 40 1280 - \n")
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 4 {
		t.Fatalf("got %d interfaces, want 4", len(got))
	}
	wlan := got[0]
	if wlan.Name != "wlan0" || wlan.Index != 30 || wlan.MTU != 1500 || !wlan.IsUp() || wlan.IsLoopback() {
		t.Fatalf("wlan0 = %+v", wlan.Interface)
	}
	addrs, _ := wlan.Addrs()
	if len(addrs) != 3 || addrs[0].String() != "192.168.1.23/24" || addrs[2].String() != "2001:db8::5/64" {
		t.Fatalf("wlan0 addresses = %v", addrs)
	}
	if !got[1].IsLoopback() {
		t.Fatal("lo is not loopback")
	}
	cell, _ := got[2].Addrs()
	if len(cell) != 1 || cell[0].String() != "10.20.30.40/30" {
		t.Fatalf("rmnet addresses = %v", cell)
	}
	tun, err := got[3].Addrs()
	if err != nil || tun == nil || len(tun) != 0 || got[3].IsUp() {
		t.Fatalf("an interface without addresses must not fall back to the OS: %v %v", tun, err)
	}
	if _, err := parseInterfaces(""); err == nil {
		t.Fatal("an empty list must be an error")
	}
}
