import string
import json
import math
import path
import webserver

class ProxmoxWatchdog
  # === KONFIGURATIONSVARIABLEN (werden aus config.json geladen) ===
  var pve_host
  var pve_node
  var pve_api_token
  var kuma_push_url
  var gsheet_push_url
  var gsheet_interval_ticks
  var git_raw_url
  
  var dry_run
  var simulate_freeze
  var check_interval_s
  var freeze_min_watts
  var freeze_max_delta
  var softoff_watts
  var soft_threshold
  var hard_threshold
  var off_time_s
  var cooldown_checks

  # === INTERNE LAUFZEIT-VARIABLEN ===
  var tick_count
  var gsheet_tick_count
  var fail_count
  var cooldown_count
  var reboot_locked
  var soft_reboot_sent
  var last_power
  var prev_power
  var last_status_msg
  var script_commit

  def init()
    self.simulate_freeze = false
    self.tick_count = 0
    self.gsheet_tick_count = 0
    self.fail_count = 0
    self.cooldown_count = 0
    self.reboot_locked = false
    self.soft_reboot_sent = false
    self.last_power = 0.0
    self.prev_power = 0.0
    self.last_status_msg = "Booting_Watchdog"
    self.script_commit = self.load_commit()
    
    # Konfiguration aus Datei laden
    self.load_config()
    
    tasmota.cmd("Power ON")
    tasmota.add_driver(self)
    print("Proxmox-Watchdog: Gestartet (DRY_RUN=" .. str(self.dry_run) .. ", Commit " .. self.script_commit .. ").")
  end

  # Hilfsfunktion: Wert aus Map holen oder Fallback nutzen
  def get_val(map_obj, key, default_val)
    if map_obj != nil && map_obj.find(key) != nil
      return map_obj[key]
    end
    return default_val
  end

  # Liest die config.json aus dem Tasmota-Dateisystem
  def load_config()
    var c = nil
    if path.exists("config.json")
      try
        var f = open("config.json", "r")
        c = json.load(f.read())
        f.close()
        print("Watchdog: config.json erfolgreich geladen.")
      except .. as e, m
        print("Watchdog: FEHLER beim Lesen der config.json:", e, m)
      end
    else
      print("Watchdog: WARNUNG - Keine config.json gefunden! Nutze Fallback-Werte.")
    end

    # Werte zuweisen (mit sicheren Standardwerten als Fallback)
    self.pve_host              = str(self.get_val(c, "pve_host", "https://192.168.1.100:8006"))
    self.pve_node              = str(self.get_val(c, "pve_node", "pve"))
    self.pve_api_token         = str(self.get_val(c, "pve_api_token", ""))
    self.kuma_push_url         = str(self.get_val(c, "kuma_push_url", ""))
    self.gsheet_push_url       = str(self.get_val(c, "gsheet_push_url", ""))
    self.gsheet_interval_ticks = int(self.get_val(c, "gsheet_interval_ticks", 1))
    self.git_raw_url           = str(self.get_val(c, "git_raw_url", ""))
    
    self.dry_run               = bool(self.get_val(c, "dry_run", true))
    self.check_interval_s      = int(self.get_val(c, "check_interval_s", 60))
    self.freeze_min_watts      = real(self.get_val(c, "freeze_min_watts", 75.0))
    self.freeze_max_delta      = real(self.get_val(c, "freeze_max_delta", 3.0))
    self.softoff_watts         = real(self.get_val(c, "softoff_watts", 15.0))
    self.soft_threshold        = int(self.get_val(c, "soft_threshold", 3))
    self.hard_threshold        = int(self.get_val(c, "hard_threshold", 5))
    self.off_time_s            = int(self.get_val(c, "off_time_s", 15))
    self.cooldown_checks       = int(self.get_val(c, "cooldown_checks", 8))
  end

  # Speichert aktuelle Einstellungen zurück in die config.json
  def save_config()
    var c = {
      "pve_host": self.pve_host,
      "pve_node": self.pve_node,
      "pve_api_token": self.pve_api_token,
      "kuma_push_url": self.kuma_push_url,
      "gsheet_push_url": self.gsheet_push_url,
      "gsheet_interval_ticks": self.gsheet_interval_ticks,
      "git_raw_url": self.git_raw_url,
      "dry_run": self.dry_run,
      "check_interval_s": self.check_interval_s,
      "freeze_min_watts": self.freeze_min_watts,
      "freeze_max_delta": self.freeze_max_delta,
      "softoff_watts": self.softoff_watts,
      "soft_threshold": self.soft_threshold,
      "hard_threshold": self.hard_threshold,
      "off_time_s": self.off_time_s,
      "cooldown_checks": self.cooldown_checks
    }
    var f = open("config.json", "w")
    f.write(json.dump(c))
    f.close()
    print("Watchdog: Aktuelle Konfiguration in config.json gespeichert.")
  end

  # Liest den beim letzten GitUpdate gespeicherten Commit (Kurz-SHA + Datum)
  def load_commit()
    if path.exists("autoexec.commit")
      try
        var f = open("autoexec.commit", "r")
        var c = json.load(f.read())
        f.close()
        if c != nil && c.find("sha") != nil
          var sha = str(c["sha"])
          if size(sha) == 40 sha = sha[0..6] end
          return sha .. (c.find("date") != nil ? " (" .. c["date"] .. ")" : "")
        end
      except .. as e, m
      end
    end
    return "unbekannt"
  end

  # Zerlegt git_raw_url in [owner, repo, ref, file]. Unterstützt:
  #   https://github.com/<owner>/<repo>/raw/[refs/heads/]<ref>/<file>
  #   https://raw.githubusercontent.com/<owner>/<repo>/[refs/heads/]<ref>/<file>
  def parse_git_url()
    var p = string.split(self.git_raw_url, "/")
    if size(p) < 7 return nil end
    var i = 5
    if p[2] == "github.com"
      if p[5] != "raw" return nil end
      i = 6
    elif p[2] != "raw.githubusercontent.com"
      return nil
    end
    if p[i] == "refs" && size(p) > i + 3
      i += 2
    end
    if size(p) <= i + 1 return nil end
    return [p[3], p[4], p[i], p[i + 1 .. size(p) - 1].concat("/")]
  end

  # Fragt über die GitHub-API den aktuellen Commit-SHA des Branches ab
  def fetch_commit_sha(owner, repo, ref)
    tasmota.gc()
    var wc = webclient()
    wc.set_timeouts(8000, 8000)
    wc.begin(string.format("https://api.github.com/repos/%s/%s/commits/%s", owner, repo, ref))
    wc.add_header("Accept", "application/vnd.github.sha")
    var code = wc.GET()
    var sha = (code == 200) ? string.tr(wc.get_string(), " \r\n", "") : ""
    wc.close()
    return (size(sha) == 40) ? sha : nil
  end

  def update_from_git()
    if self.git_raw_url == ""
      print("Watchdog: Keine git_raw_url in config.json hinterlegt!")
      return false
    end
    print("Watchdog: Lade neueste autoexec.be von Git...")

    # Commit-SHA ermitteln und die Datei exakt zu diesem Commit laden.
    # Das umgeht zugleich den ~5-minütigen Cache von GitHub-Raw-URLs.
    var url = self.git_raw_url
    var sha = nil
    var g = self.parse_git_url()
    if g != nil
      try
        sha = self.fetch_commit_sha(g[0], g[1], g[2])
      except .. as e, m
        print("Watchdog: GitHub-API Fehler:", e, m)
      end
      if sha != nil
        url = string.format("https://raw.githubusercontent.com/%s/%s/%s/%s", g[0], g[1], sha, g[3])
        print("Watchdog: Neuester Commit:", sha[0..6])
      else
        print("Watchdog: Commit-SHA nicht ermittelbar, nutze git_raw_url direkt.")
      end
    end

    var code = -1
    try
      # urlfetch folgt dem GitHub-Redirect, wirft bei Fehlern aber eine Exception
      code = tasmota.urlfetch(url, "autoexec.tmp")
    except .. as e, m
      print("Watchdog: Git-Download fehlgeschlagen:", e, m)
    end
    if code == 200 && path.exists("autoexec.tmp")
      var f = open("autoexec.tmp", "r")
      var content = f.read()
      f.close()
      # Plausibilitätsprüfung: keine HTML-Fehlerseite o.ä. installieren
      if size(content) > 100 && string.find(content, "class ProxmoxWatchdog") >= 0
        var out = open("autoexec.be", "w")
        out.write(content)
        out.close()
        path.remove("autoexec.tmp")
        # Installierten Commit merken (wird im Hauptmenü angezeigt)
        var cf = open("autoexec.commit", "w")
        cf.write(json.dump({"sha": sha != nil ? sha : "unbekannt", "date": tasmota.time_str(tasmota.rtc()["local"])}))
        cf.close()
        print("Watchdog: Git-Update erfolgreich! Lade Skript neu (config.json bleibt erhalten)...")
        tasmota.set_timer(500, / -> load("autoexec.be"))
        return true
      end
      print("Watchdog: Heruntergeladene Datei ist kein gültiges Watchdog-Skript!")
    end
    if path.exists("autoexec.tmp")
      path.remove("autoexec.tmp")
    end
    print("Watchdog: Git-Update fehlgeschlagen! HTTP-Code:", code)
    return false
  end

  def get_energy_data()
    if self.simulate_freeze
      return [82.6, 0.0]
    end
    var sensors = json.load(tasmota.read_sensors())
    if sensors != nil && sensors.find("ENERGY") != nil
      var e = sensors["ENERGY"]
      var p = e.find("Power") != nil ? real(e["Power"]) : -1.0
      var t = e.find("Total") != nil ? real(e["Total"]) : 0.0
      return [p, t]
    end
    return [-1.0, 0.0]
  end

  def is_proxmox_alive()
    if self.simulate_freeze
      return false
    end
    var wc = webclient()
    wc.set_timeouts(3000, 3000)
    wc.begin(self.pve_host .. "/api2/json/access/domains")
    var code = wc.GET()
    wc.close()
    # Nur echte HTTP-Statuscodes zählen als "erreichbar". Bei HTTPS liefert
    # der Tasmota-Webclient bei Verbindungsfehlern auch POSITIVE Fehlercodes
    # (z.B. 2), daher reicht "code > 0" nicht aus.
    return (code >= 100 && code < 600)
  end

  def trigger_proxmox_api_reboot()
    self.soft_reboot_sent = true
    if self.dry_run
      print("Watchdog [TROCKENLAUF]: STUFE 1 - Würde jetzt Proxmox API-Reboot senden.")
      self.last_status_msg = "DRYRUN_Soft_Reboot"
      return true
    end

    print("Watchdog: STUFE 1 - Sende Reboot-Command an Proxmox API...")
    var wc = webclient()
    wc.set_timeouts(3000, 3000)
    var url = string.format("%s/api2/json/nodes/%s/status", self.pve_host, self.pve_node)
    wc.begin(url)
    wc.add_header("Authorization", self.pve_api_token)
    wc.add_header("Content-Type", "application/x-www-form-urlencoded")
    var code = wc.POST("command=reboot")
    wc.close()
    
    if code == 200
      self.last_status_msg = "PVE_API_Reboot_Sent"
      return true
    else
      self.last_status_msg = "PVE_API_Unreachable"
      return false
    end
  end

  def push_kuma(status, msg)
    if self.kuma_push_url == ""
      return
    end
    var base_url = string.split(self.kuma_push_url, "?")[0]
    
    var wc = webclient()
    wc.set_timeouts(2000, 2000)
    var prefix = self.dry_run ? "DRY_" : ""
    var url = string.format("%s?status=%s&msg=%s%s&ping=%.1f", 
                            base_url, status, prefix, msg, self.last_power)
    wc.begin(url)
    var code = wc.GET()
    wc.close()
  end

  def push_gsheet(total_kwh)
    if self.gsheet_push_url == ""
      return
    end
    var base_url = string.split(self.gsheet_push_url, "?")[0]
    var prefix = self.dry_run ? "DRY_" : ""
    var url = string.format("%s?power=%.1f&total=%.3f&status=%s%s", 
                            base_url, self.last_power, total_kwh, prefix, self.last_status_msg)
    
    # Freien Heap-Speicher für TLS-Handshake bereinigen
    tasmota.gc()
    
    var wc = webclient()
    wc.set_timeouts(8000, 8000)
    if !wc.begin(url)
      print("Watchdog: Google Sheets URL ungültig oder TLS-Init fehlgeschlagen")
      return
    end
    var code = wc.GET()
    wc.close()

    if code == 302 || code == 200
      print("Watchdog: Google Sheets Log OK")
    else
      print("Watchdog: Google Sheets Log Fehler, Code:", code)
    end
  end

  def trigger_power_cycle(reason)
    if self.dry_run
      print(string.format("Watchdog [TROCKENLAUF]: STUFE 2 (%s) - Würde Relais für %ds ausschalten!", reason, self.off_time_s))
      self.last_status_msg = "DRYRUN_PowerCycle_" .. reason
      self.push_kuma("up", self.last_status_msg)
      self.push_gsheet_now()
      tasmota.set_timer(self.off_time_s * 1000, / -> self.restore_power())
      return
    end

    print(string.format("Watchdog: STUFE 2 KRITISCH (%s) - Starte harten Power-Cycle...", reason))
    self.last_status_msg = "Hard_PowerCycle_" .. reason
    self.push_kuma("up", self.last_status_msg)
    
    tasmota.cmd("Power OFF")
    tasmota.set_timer(self.off_time_s * 1000, / -> self.restore_power())
    # Power-Cycle sofort in Google Sheets protokollieren (nach dem Ausschalten,
    # damit der langsame TLS-Request das Abschalten nicht verzögert)
    self.push_gsheet_now()
  end

  # Google Sheets sofort beschreiben (unabhängig vom Tick-Intervall)
  def push_gsheet_now()
    self.gsheet_tick_count = 0
    self.push_gsheet(self.get_energy_data()[1])
  end

  # Google Sheets im konfigurierten Tick-Intervall beschreiben
  def gsheet_tick(total_kwh)
    self.gsheet_tick_count += 1
    if self.gsheet_tick_count >= self.gsheet_interval_ticks
      self.gsheet_tick_count = 0
      self.push_gsheet(total_kwh)
    end
  end

  def restore_power()
    if self.dry_run
      print("Watchdog [TROCKENLAUF]: Timer abgelaufen - Würde Strom wieder einschalten.")
    else
      print("Watchdog: Schalte Strom wieder EIN.")
      tasmota.cmd("Power ON")
    end
    self.cooldown_count = self.cooldown_checks
    self.fail_count = 0
    self.soft_reboot_sent = false
    self.reboot_locked = true 
    self.last_status_msg = "Wait_For_PVE_Boot"
    self.push_gsheet_now()
  end

  def every_second()
    self.tick_count += 1
    if self.tick_count < self.check_interval_s
      return
    end
    self.tick_count = 0

    self.prev_power = self.last_power
    var energy = self.get_energy_data()
    self.last_power = energy[0]
    var total_kwh = energy[1]
    var power_delta = math.abs(self.last_power - self.prev_power)
    # Zustand vor diesem Check merken (für Event-Logging in Google Sheets)
    var prev_fail = self.fail_count
    var prev_msg  = self.last_status_msg

    if self.cooldown_count > 0
      self.cooldown_count -= 1
      self.last_status_msg = string.format("Boot_Cooldown_%d", self.cooldown_count)
      self.push_kuma("up", self.last_status_msg)
      self.gsheet_tick(total_kwh)
      return
    end

    if self.is_proxmox_alive()
      self.fail_count = 0
      self.reboot_locked = false
      self.soft_reboot_sent = false
      self.last_status_msg = "OK_PVE_Online"
    else
      var is_frozen  = (self.last_power >= self.freeze_min_watts && power_delta <= self.freeze_max_delta)
      var is_softoff = (self.last_power > 0.5 && self.last_power <= self.softoff_watts)

      if is_frozen || is_softoff
        self.fail_count += 1
        var state_type = is_frozen ? "FREEZE" : "SOFTOFF"
        print(string.format("Watchdog: %s erkannt (%.1f W, Delta %.2f W). Fail %d/%d", 
                            state_type, self.last_power, power_delta, self.fail_count, self.hard_threshold))
        self.last_status_msg = string.format("%s_Wait_%d", state_type, self.fail_count)

        if is_frozen && self.fail_count == self.soft_threshold && !self.soft_reboot_sent
          self.trigger_proxmox_api_reboot()
          # Ergebnis des API-Reboots an den Fail-Status anhängen statt ihn zu überschreiben
          self.last_status_msg = string.format("%s_Wait_%d_%s", state_type, self.fail_count, self.last_status_msg)
        end

        if self.fail_count >= self.hard_threshold
          if !self.reboot_locked
            self.trigger_power_cycle(state_type)
            return
          else
            self.last_status_msg = "LOCKED_After_Reboot"
          end
        end
      else
        self.fail_count = 0
        self.last_status_msg = string.format("PVE_Busy_%.0fW", self.last_power)
      end
    end

    self.push_kuma("up", self.last_status_msg)

    # Fehlerzähler hat sich geändert (Fail +1 oder Reset auf 0) -> sofort loggen.
    # Gleichbleibende Meldungen (z.B. dauerhaftes LOCKED_After_Reboot) werden
    # nicht jede Minute wiederholt, sondern laufen über das normale Intervall.
    if self.fail_count != prev_fail && self.last_status_msg != prev_msg
      self.push_gsheet_now()
    else
      # Google Sheets Logging nach konfiguriertem Tick-Intervall
      self.gsheet_tick(total_kwh)
    end
  end

  def web_sensor()
    var mode_str = self.dry_run ? "TROCKENLAUF (Sicher)" : "SCHARF (Aktiv)"
    if self.simulate_freeze
      mode_str += " [SIMULATION]"
    end
    var msg = string.format(
      "{s}Watchdog Modus{m}%s{e}" ..
      "{s}PVE Watchdog Status{m}%s{e}" ..
      "{s}PVE Fehlerzähler{m}%d / %d (API bei %d){e}" ..
      "{s}Skript-Commit{m}%s{e}",
      mode_str, self.last_status_msg, self.fail_count, self.hard_threshold, self.soft_threshold,
      self.script_commit
    )
    tasmota.web_send_decimal(msg)
  end

  # Button im Tasmota-Hauptmenü: lädt die aktuelle Skriptversion von Git.
  # Nutzt den Konsolenbefehl "GitUpdate" über die HTTP-API (/cm), dadurch
  # ist kein eigener Webserver-Handler nötig (Hot-Reload-sicher).
  def web_add_main_button()
    webserver.content_send(
      "<p></p><button onclick=\"if(confirm('Watchdog-Skript von Git aktualisieren?')){" ..
      "this.disabled=true;this.innerText='Lade Update...';" ..
      "fetch('cm?cmnd=GitUpdate').then(r=>r.json()).then(j=>{alert(j.GitUpdate);location.reload();})" ..
      ".catch(e=>{alert('Fehler: '+e);location.reload();});}\">" ..
      "Watchdog-Skript von Git aktualisieren</button>")
    # Button: config.json neu einlesen (ohne Neustart der Steckdose)
    webserver.content_send(
      "<p></p><button onclick=\"if(confirm('config.json neu laden? Laufzeit-Änderungen (z.B. dry_run) werden überschrieben.')){" ..
      "this.disabled=true;" ..
      "fetch('cm?cmnd=ReloadConfig').then(r=>r.json()).then(j=>{alert(j.ReloadConfig);location.reload();})" ..
      ".catch(e=>{alert('Fehler: '+e);location.reload();});}\">" ..
      "Watchdog-Konfiguration neu laden</button>")
  end
end

# Bestehende Instanz & Befehle sauber entfernen (Hot-Reload-fähig)
if global.watchdog != nil
  tasmota.remove_driver(global.watchdog)
end
tasmota.remove_cmd("GitUpdate")
tasmota.remove_cmd("ReloadConfig")

# Neu starten und Tasmota-Konsolenbefehle registrieren
global.watchdog = ProxmoxWatchdog()
tasmota.add_cmd("GitUpdate", def (cmd, idx, payload)
  var ok = global.watchdog.update_from_git()
  tasmota.resp_cmnd(json.dump({"GitUpdate": ok ? "OK - Skript aktualisiert und neu geladen" : "FEHLER - siehe Konsole"}))
end)
tasmota.add_cmd("ReloadConfig", def (cmd, idx, payload)
  global.watchdog.load_config()
  tasmota.resp_cmnd(json.dump({"ReloadConfig": "OK - config.json geladen (" ..
    (global.watchdog.dry_run ? "TROCKENLAUF" : "SCHARF") .. ")"}))
end)
