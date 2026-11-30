package main

import (
	"encoding/json"
	"fmt"
	"log"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	usageFilePath  = "/etc/ip-qos/usage.json"
	statusFilePath = "/tmp/ip-qos-status.json"
	pollInterval   = 3 * time.Second
)

// GlobalConfig 全局配置
type GlobalConfig struct {
	Enabled          bool
	LanIface         string
	WanIface         string
	DefaultLimitKbps int64
}

// Rule 定义单个 IP 的限速与配额规则
type Rule struct {
	IP             string `json:"ip"`
	MaxRateKbps    int64  `json:"max_rate_kbps"`
	DailyQuotaMB   int64  `json:"daily_quota_mb"`
	MonthlyQuotaMB int64  `json:"monthly_quota_mb"`
	LimitRateKbps  int64  `json:"limit_rate_kbps"`
}

// IPStats 记录单个 IP 的实时速率与周期流量
type IPStats struct {
	IP           string `json:"ip"`
	UpBytes      uint64 `json:"up_bytes"`
	DownBytes    uint64 `json:"down_bytes"`
	UpRateKbps   int64  `json:"up_rate_kbps"`
	DownRateKbps int64  `json:"down_rate_kbps"`
	DailyBytes   uint64 `json:"daily_bytes"`
	MonthlyBytes uint64 `json:"monthly_bytes"`
	Throttled    bool   `json:"throttled"`
	Reason       string `json:"reason,omitempty"`
}

type UsageStore struct {
	LastDay   int                 `json:"last_day"`
	LastMonth int                 `json:"last_month"`
	Stats     map[string]*IPStats `json:"stats"`
}

type nftOutput struct {
	Nftables []struct {
		Rule *struct {
			Comment string `json:"comment"`
			Expr    []struct {
				Counter *struct {
					Bytes uint64 `json:"bytes"`
				} `json:"counter"`
			} `json:"expr"`
		} `json:"rule"`
	} `json:"nftables"`
}

func main() {
	log.Println("ip-qosd starting...")

	store := loadUsage()
	globalCfg, rules := loadUCIConfig()

	initNftables(rules)
	initTC(globalCfg)

	prevCounters := make(map[string]uint64)
	activeThrottles := make(map[string]uint32)
	var nextMark uint32 = 100
	lastRuleSig := ruleSignature(rules)

	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	for {
		select {
		case <-ticker.C:
			if checkPeriodReset(store) {
				for ip, mark := range activeThrottles {
					clearThrottle(globalCfg, ip, mark)
				}
				activeThrottles = make(map[string]uint32)
			}

			globalCfg, rules = loadUCIConfig()
			if !globalCfg.Enabled {
				continue
			}

			if sig := ruleSignature(rules); sig != lastRuleSig {
				initNftables(rules)
				lastRuleSig = sig
				prevCounters = make(map[string]uint64)
				for ip, mark := range activeThrottles {
					for _, r := range rules {
						if r.IP == ip {
							limit := r.LimitRateKbps
							if limit <= 0 {
								limit = globalCfg.DefaultLimitKbps
							}
							applyThrottle(globalCfg, ip, mark, limit)
							break
						}
					}
				}
			}

			counters := readNftCounters()
			secs := int64(pollInterval.Seconds())

			for _, rule := range rules {
				st, ok := store.Stats[rule.IP]
				if !ok {
					st = &IPStats{IP: rule.IP}
					store.Stats[rule.IP] = st
				}

				upKey := "up:" + rule.IP
				downKey := "down:" + rule.IP

				upTotal := counters[upKey]
				downTotal := counters[downKey]

				var upDelta, downDelta uint64
				if prevUp, exists := prevCounters[upKey]; exists && upTotal >= prevUp {
					upDelta = upTotal - prevUp
				}
				if prevDown, exists := prevCounters[downKey]; exists && downTotal >= prevDown {
					downDelta = downTotal - prevDown
				}

				prevCounters[upKey] = upTotal
				prevCounters[downKey] = downTotal

				st.UpBytes += upDelta
				st.DownBytes += downDelta
				st.DailyBytes += upDelta + downDelta
				st.MonthlyBytes += upDelta + downDelta
				st.UpRateKbps = int64(upDelta*8/1000) / secs
				st.DownRateKbps = int64(downDelta*8/1000) / secs

				// 判定是否需要限速
				if !st.Throttled {
					if rule.DailyQuotaMB > 0 && st.DailyBytes >= uint64(rule.DailyQuotaMB)*1024*1024 {
						st.Throttled = true
						st.Reason = "daily_quota"
					} else if rule.MonthlyQuotaMB > 0 && st.MonthlyBytes >= uint64(rule.MonthlyQuotaMB)*1024*1024 {
						st.Throttled = true
						st.Reason = "monthly_quota"
					} else if rule.MaxRateKbps > 0 && (st.UpRateKbps > rule.MaxRateKbps || st.DownRateKbps > rule.MaxRateKbps) {
						st.Throttled = true
						st.Reason = "rate_limit"
					}
				}

				if st.Throttled {
					if _, applied := activeThrottles[rule.IP]; !applied {
						limit := rule.LimitRateKbps
						if limit <= 0 {
							limit = globalCfg.DefaultLimitKbps
						}
						mark := nextMark
						nextMark++
						applyThrottle(globalCfg, rule.IP, mark, limit)
						activeThrottles[rule.IP] = mark
					}
				}
			}

			writeJSON(statusFilePath, store.Stats)
			writeJSON(usageFilePath, store)

		case sig := <-sigCh:
			log.Printf("received signal %v, saving state and exiting...", sig)
			writeJSON(usageFilePath, store)
			cleanupNftables()
			cleanupTC(globalCfg)
			return
		}
	}
}

func loadUCIConfig() (GlobalConfig, []Rule) {
	cfg := GlobalConfig{
		Enabled:          true,
		LanIface:         "br-lan",
		WanIface:         "eth1",
		DefaultLimitKbps: 512,
	}
	out, err := exec.Command("uci", "show", "ip-qos").Output()
	if err != nil {
		return cfg, nil
	}

	ruleMap := make(map[string]*Rule)
	var ruleOrder []string

	for _, line := range strings.Split(string(out), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		parts := strings.SplitN(line, "=", 2)
		if len(parts) != 2 {
			continue
		}
		key := parts[0]
		val := strings.Trim(parts[1], "'\"")

		if val == "rule" && strings.HasPrefix(key, "ip-qos.") && strings.Count(key, ".") == 1 {
			sec := strings.TrimPrefix(key, "ip-qos.")
			if _, exists := ruleMap[sec]; !exists {
				ruleMap[sec] = &Rule{}
				ruleOrder = append(ruleOrder, sec)
			}
			continue
		}

		switch key {
		case "ip-qos.global.enabled":
			cfg.Enabled = val == "1"
		case "ip-qos.global.lan_iface":
			cfg.LanIface = val
		case "ip-qos.global.wan_iface":
			cfg.WanIface = val
		case "ip-qos.global.default_limit_kbps":
			if v, e := strconv.ParseInt(val, 10, 64); e == nil {
				cfg.DefaultLimitKbps = v
			}
		default:
			trimmed := strings.TrimPrefix(key, "ip-qos.")
			dotIdx := strings.Index(trimmed, ".")
			if dotIdx == -1 {
				continue
			}
			sec := trimmed[:dotIdx]
			field := trimmed[dotIdx+1:]
			r, exists := ruleMap[sec]
			if !exists {
				continue
			}
			switch field {
			case "ip":
				r.IP = val
			case "max_rate_kbps":
				r.MaxRateKbps, _ = strconv.ParseInt(val, 10, 64)
			case "daily_quota_mb":
				r.DailyQuotaMB, _ = strconv.ParseInt(val, 10, 64)
			case "monthly_quota_mb":
				r.MonthlyQuotaMB, _ = strconv.ParseInt(val, 10, 64)
			case "limit_rate_kbps":
				r.LimitRateKbps, _ = strconv.ParseInt(val, 10, 64)
			}
		}
	}

	var rules []Rule
	for _, sec := range ruleOrder {
		if r := ruleMap[sec]; r.IP != "" {
			rules = append(rules, *r)
		}
	}
	return cfg, rules
}

func ruleSignature(rules []Rule) string {
	var ips []string
	for _, r := range rules {
		ips = append(ips, r.IP)
	}
	return strings.Join(ips, ",")
}

func initNftables(rules []Rule) {
	var sb strings.Builder
	sb.WriteString("add table inet ip_qos\n")
	sb.WriteString("flush table inet ip_qos\n")
	sb.WriteString("add chain inet ip_qos forward { type filter hook forward priority -10; policy accept; }\n")
	for _, r := range rules {
		sb.WriteString(fmt.Sprintf("add rule inet ip_qos forward ip saddr %s counter comment \"up:%s\"\n", r.IP, r.IP))
		sb.WriteString(fmt.Sprintf("add rule inet ip_qos forward ip daddr %s counter comment \"down:%s\"\n", r.IP, r.IP))
	}
	if err := runNftScript(sb.String()); err != nil {
		log.Printf("init nftables failed: %v", err)
	}
}

func cleanupNftables() {
	_ = exec.Command("nft", "delete", "table", "inet", "ip_qos").Run()
}

func readNftCounters() map[string]uint64 {
	res := make(map[string]uint64)
	out, err := exec.Command("nft", "-j", "list", "table", "inet", "ip_qos").Output()
	if err != nil {
		return res
	}
	var parsed nftOutput
	if err := json.Unmarshal(out, &parsed); err != nil {
		return res
	}
	for _, item := range parsed.Nftables {
		if item.Rule == nil || item.Rule.Comment == "" {
			continue
		}
		for _, expr := range item.Rule.Expr {
			if expr.Counter != nil {
				res[item.Rule.Comment] = expr.Counter.Bytes
			}
		}
	}
	return res
}

func initTC(cfg GlobalConfig) {
	for _, iface := range []string{cfg.LanIface, cfg.WanIface} {
		if iface == "" {
			continue
		}
		_ = exec.Command("tc", "qdisc", "del", "dev", iface, "root").Run()
		_ = exec.Command("tc", "qdisc", "add", "dev", iface, "root", "handle", "1:", "htb", "default", "999").Run()
		_ = exec.Command("tc", "class", "add", "dev", iface, "parent", "1:", "classid", "1:999", "htb", "rate", "1000mbit").Run()
	}
}

func cleanupTC(cfg GlobalConfig) {
	for _, iface := range []string{cfg.LanIface, cfg.WanIface} {
		if iface != "" {
			_ = exec.Command("tc", "qdisc", "del", "dev", iface, "root").Run()
		}
	}
}

func applyThrottle(cfg GlobalConfig, ip string, mark uint32, limitKbps int64) {
	rateStr := fmt.Sprintf("%dkbit", limitKbps)
	classID := fmt.Sprintf("1:%d", mark)
	handleStr := fmt.Sprintf("%d", mark)

	for _, iface := range []string{cfg.LanIface, cfg.WanIface} {
		if iface == "" {
			continue
		}
		_ = exec.Command("tc", "class", "add", "dev", iface, "parent", "1:", "classid", classID, "htb", "rate", rateStr, "ceil", rateStr).Run()
		_ = exec.Command("tc", "filter", "add", "dev", iface, "protocol", "ip", "parent", "1:", "prio", "1", "handle", handleStr, "fw", "flowid", classID).Run()
	}

	script := fmt.Sprintf(
		"add rule inet ip_qos forward ip saddr %s meta mark set %d comment \"throttle:%s\"\n"+
			"add rule inet ip_qos forward ip daddr %s meta mark set %d comment \"throttle:%s\"\n",
		ip, mark, ip, ip, mark, ip,
	)
	_ = runNftScript(script)
	log.Printf("throttled %s to %s (mark %d)", ip, rateStr, mark)
}

func clearThrottle(cfg GlobalConfig, ip string, mark uint32) {
	classID := fmt.Sprintf("1:%d", mark)
	for _, iface := range []string{cfg.LanIface, cfg.WanIface} {
		if iface != "" {
			_ = exec.Command("tc", "class", "del", "dev", iface, "classid", classID).Run()
		}
	}
	log.Printf("cleared throttle for %s", ip)
}

func runNftScript(script string) error {
	cmd := exec.Command("nft", "-f", "-")
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	go func() {
		defer stdin.Close()
		_, _ = stdin.Write([]byte(script))
	}()
	return cmd.Run()
}

func checkPeriodReset(store *UsageStore) bool {
	now := time.Now()
	reset := false
	if store.LastDay != now.Day() {
		for _, s := range store.Stats {
			s.DailyBytes = 0
			s.Throttled = false
			s.Reason = ""
		}
		store.LastDay = now.Day()
		reset = true
	}
	if store.LastMonth != int(now.Month()) {
		for _, s := range store.Stats {
			s.MonthlyBytes = 0
			s.Throttled = false
			s.Reason = ""
		}
		store.LastMonth = int(now.Month())
		reset = true
	}
	return reset
}

func loadUsage() *UsageStore {
	now := time.Now()
	store := &UsageStore{
		LastDay:   now.Day(),
		LastMonth: int(now.Month()),
		Stats:     make(map[string]*IPStats),
	}
	data, err := os.ReadFile(usageFilePath)
	if err == nil {
		_ = json.Unmarshal(data, store)
	}
	return store
}

func writeJSON(path string, v any) {
	_ = os.MkdirAll(filepath.Dir(path), 0755)
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return
	}
	_ = os.WriteFile(path, data, 0644)
}
