##############################################################################
# 98_HeatManager.pm
#
# FHEM-Modul zur Heizungsoptimierung: weniger Gas, ohne Komfort zu verlieren.
#
# Funktionen (jede einzeln über das Attribut hmRules schaltbar):
#   * curve: passt einmal täglich die Heizkurve an. Gestellt wird die
#     Feineinstellung des Wärmeerzeugers (bei der SolvisMax über SolvisClient
#     C15.TemperaturFeineinstellung_HK2, ±5 Stufen = Parallelverschiebung).
#     Grundlage sind die Ventilstellungen der Heizkörperthermostate und – wo
#     vorhanden – echte Raumsensoren: Ventile im Tagesmittel fast zu und kein
#     Raum zu kalt -> eine Stufe runter; ein Raum zu lange zu kalt oder ein
#     Ventil dauerhaft weit offen -> eine Stufe rauf. Höchstens eine Stufe pro
#     Tag, damit sich das träge Haus einpendeln kann. Aufheizphasen nach einem
#     Sollwertsprung (Wochenplan), Räume, die gerade Ofen oder Klima
#     mitheizen, und Räume, deren Soll von Hand über das Wochenprofil gedreht
#     wurde (hmHandDelta, z. B. Bad kurz auf 25 °C), werden nicht gewertet.
#     Ob der Wert am Regler angekommen ist, wird nach 3 min geprüft
#     (SolvisClient pausiert, solange jemand die Fernbedienung benutzt).
#   * standby: Heizkreis in Standby, wenn die Ventile praktisch zu sind.
#     Getrennte Schwellen (Hysterese) und eine Mindestverweildauer verhindern
#     das ständige Hin- und Herschalten einer Ein-Schwellen-Logik.
#   * klima: steht das Ventil eines Raums lange weit offen, heizt das
#     Klimagerät mit, statt dass die Heizkurve für alle steigt. Nur im
#     Zeitfenster, mit Freigabe der Klima-Heizgrenze, genug Akku (oder
#     erlaubtem Netzstrom), begrenzten Starts und Mindestlauf-/Pausenzeiten.
#     Läuft die vorhandene Solar-Automatik der Klima (auto_on), hält sich das
#     Modul raus. Stromausfall (kein Netz am Wechselrichter) sperrt die Klima.
#   * ofen: erkennt am Stahleinsatz und an den Kacheln, ob der Kachelofen
#     brennt oder noch Wärme abgibt, und nimmt solange die Thermostate der
#     mitbeheizten Räume zurück. Danach wird der vorherige Zustand
#     wiederhergestellt – aber nur, wenn niemand inzwischen selbst etwas
#     eingestellt hat.
#   * sonne: ist morgens für den Tag viel PV angesagt (= Sonne durch die
#     Fenster) und mittags nicht zu kalt, wird die Heizkurve für das
#     Sonnenfenster eine Stufe abgesenkt und danach zurückgestellt.
#   * saison: Heizbeginn/-ende nach DWD-Prognose: mehrere Tage kühl -> alle
#     Thermostate auf auto (Wochenplan), mehrere Tage warm -> auf off (manual),
#     wie im Sommer von Hand üblich (schont die Batterien der Thermostate).
#   * rampe: steht im Wochenprofil eines Thermostats in hmRampMinutes ein
#     Sprung nach oben an (mindestens hmRampMinDelta), wird vorher der
#     Zwischenwert gesetzt ("desiredTemperature auto <Mittel>": ein Funkbefehl,
#     das Thermostat bleibt im Automatikbetrieb und folgt ab dem Schaltpunkt
#     wieder dem Profil). Die Ventile öffnen dadurch nicht alle gleichzeitig
#     weit, was die Klima-Regel morgens unnötig auslösen kann.
#   * tag: Nachregelung tagsüber. Die Heizkurve wird sonst nur einmal täglich
#     angepasst; nach einer Umstellung am Regler oder bei einem Kälteeinbruch
#     ist das zu träge. Stündlich im Fenster hmDayTimes: Ventile im Mittel
#     seit hmDayMinutes über hmDayValve und mindestens hmDayColdRooms Räume
#     hmDayColdDelta unter Soll -> Feineinstellung eine Stufe rauf, höchstens
#     hmDayMaxSteps Stufen pro Tag. Nur nach oben (Komfort); abgesenkt wird
#     weiter nur bei der Tagesauswertung. Nicht bei Aufheizphase, Ofen, Klima,
#     Sonnenabsenkung, Bedienung am Regler, Standby, Abwesenheit.
#   * frost: Grundtemperatur für einen Heizkreis, der sonst in Standby steht
#     (z. B. leere Wohnung). Fällt der Raumsensor hmFrostSensor unter hmFrostOn,
#     wird der Heizkreis auf hmFrostModeHeat gestellt, ab hmFrostOff zurück auf
#     hmFrostModeIdle. Eingeschaltet wird nur aus hmFrostModeIdle, zurück nur,
#     wenn die Regel selbst eingeschaltet hat und noch hmFrostModeHeat steht -
#     eine Betriebsart von Hand bleibt unangetastet. Sensor älter als
#     hmFrostMaxAge -> Meldung (höchstens alle 6 h), nichts schalten; älter
#     als hmFrostFailAge (24 h) -> Notbetrieb hmFrostModeFail (Nacht), bis der
#     Sensor wieder liefert. Ohne
#     hmFrostSensor ist die Regel aus. Sie simuliert immer, bis sie in hmLive
#     steht (auch bei hmSimulate 0).
#
# Standard ist der Simulationsmodus (hmSimulate 1): das Modul misst, rechnet
# und schreibt in Readings (sim_<regel>, last_action), was es tun würde, schaltet
# aber nichts. Regeln in hmLive schalten trotzdem echt - so lassen sich die
# Regeln einzeln scharf schalten. Geschaltet wird ausschließlich über
# HeatManager_Do.
#
# Das Modul steuert nur über konfigurierbare Fremdgeräte (Attribute) und hält
# keine eigene Hardware.
#
# Autor:    ahlers2mi
# Version:  v0.13.0
# Lizenz:   GPL v2 oder höher (wie FHEM)
##############################################################################

package main;

use strict;
use warnings;
# Nichts in den Namensraum main importieren: andere Module nutzen dort ihr
# eigenes encode_json/decode_json (JSON::XS) bzw. timelocal.
use Time::Local ();
use JSON::PP ();

# Von fhem.pl bereitgestellte Globals.
use vars qw($init_done %defs %attr $readingFnAttributes);

my $HM_VERSION = "0.13.0";

# Regeln, die nur echt schalten, wenn sie in hmLive stehen - unabhängig von
# hmSimulate und hmSimOnly. Für Regeln, die bei bestehenden Installationen
# neu hinzukommen (hmSimOnly steht dort oft auf none).
my %HM_needLive = (frost => 1);

# Voreinstellungen aller Attribute. Sie passen zur Anlage des Autors und lassen
# sich einzeln per attr überschreiben; HeatManager_A liest Attribut oder Default.
my %HM_defaults = (
    # --- allgemein ---
    hmSimulate          => 1,                                   # 1 = nur rechnen und protokollieren
    hmRules             => "curve,standby,klima,ofen,sonne,saison,rampe,tag,frost", # aktive Regeln
    hmLive              => "",                                  # Regeln, die trotz hmSimulate 1 echt schalten
    hmSimOnly           => "tag",                               # Regeln, die immer simulieren (neue Regeln), außer sie stehen in hmLive; none = keine
    hmSampleInterval    => 300,                                 # Messintervall in s (min. 60)
    hmNotifyCmd         => "",                                  # FHEM-Befehl für Meldungen, $MSG wird ersetzt
    hmOutdoorSensor     => "Mobil3data:temperature",            # Außentemperatur
    hmFlowSensor        => "mySolvis:S12.Vorlauftemperatur_HK1",# Vorlauftemperatur (nur Anzeige)
    # --- Thermostate / Räume ---
    hmThermostats       => "type=HeatingThermostat",            # devspec der Heizkörperthermostate
    hmIgnore            => "",                                  # nie bewerten (z. B. Keller)
    hmRoomSensors       => "",                                  # Thermostat:Raumsensor[:Reading]
    hmCurveRooms        => "",                                  # nur diese Thermostate zählen für das Ventilmittel (leer = alle)
    # --- Wärmeerzeuger ---
    hmHeater            => "mySolvis",                          # SolvisClient-Gerät
    hmFineReading       => "C15.TemperaturFeineinstellung_HK2", # Feineinstellung der Heizkurve
    hmModeReading       => "C12.Anlagenmodus_HK2",              # Betriebsart des Heizkreises
    # --- Regel curve ---
    hmFineMin           => -3,                                  # untere Grenze der Feineinstellung
    hmFineMax           => 2,                                   # obere Grenze
    hmCheckTime         => "05:00",                             # tägliche Auswertung
    hmValveLow          => 10,                                  # Ventilmittel 24 h darunter -> -1
    hmValveHigh         => 60,                                  # ein Raum im Mittel darüber -> +1
    hmColdDelta         => 0.5,                                 # K unter Soll gilt als zu kalt
    hmColdMinutes       => 60,                                  # so lange zu kalt -> +1
    hmWarmDelta         => 0,                                   # Raumsensor >= Soll + so viele K: offenes Ventil zählt nicht für hmValveHigh (99 = aus)
    hmColdValve         => 80,                                  # "zu kalt" zählt nur, wenn das Ventil mindestens so weit offen ist (0 = immer)
    hmRampIgnore        => 90,                                  # min nach Sollwertsprung nicht werten
    hmHandDelta         => 0.5,                                 # mehr als so viele K über Profil = von Hand gedreht, nicht werten (0 = aus)
    hmMinSamplesPct     => 50,                                  # Mindestanteil gemessener Zeit
    # --- Regel standby ---
    hmStandbyLow        => 1.5,                                 # Ventilmittel darunter -> Standby
    hmStandbyHigh       => 3,                                   # darüber -> wieder Betrieb
    hmStandbyMinTime    => 30,                                  # min Mindestverweildauer je Zustand
    hmStandbyModeOn     => "Standby",                           # Wert für hmModeReading: Standby
    hmStandbyModeOff    => "Timer",                             # Wert für hmModeReading: Betrieb
    # --- Regel ofen ---
    hmOvenSensor        => "MQTT2_MAX6675_01:Temperatur",       # Thermoelement am Stahleinsatz
    hmOvenTileSensor    => "XMI_158d00045d0119:temperature",    # Sensor auf den Kacheln
    hmOvenBurn          => 60,                                  # Einsatz darüber -> brennt
    hmOvenStore         => 35,                                  # Kacheln darüber -> speichert (Hyst. 2 K)
    hmOvenTemp          => 17,                                  # Soll der Ofenräume, solange er heizt
    hmOvenRooms         => "MAX_040549 MAX_0437c3 MAX_06e2ff",  # Wohnzimmer, Gästezimmer, Bad Altbau
    # --- Regel klima ---
    hmClimaRoom         => "MAX_040549",                        # Thermostat, dessen Ventil auslöst
    hmClimaDevice       => "d_clima_gaestezimmer",              # Automatik-Dummy (autoTemperature, auto_on)
    hmClimaAc           => "net_ac_86E6",                       # Klimagerät (power, mode)
    hmClimaGate         => "d_klima_heizgrenze",                # Reading freigabe on/off
    hmClimaAffected     => "MAX_0404e5 MAX_040549",             # Räume, die die Klima mitheizt
    hmClimaValve        => 50,                                  # Ventilmittel % für den Start
    hmClimaValveMinutes => 60,                                  # gemittelt über diese Minuten
    hmClimaTimes        => "07:00-20:30",                       # Zeitfenster (abends: Nachbarin)
    hmClimaSetTemp      => 26,                                  # 26 an der Klima ~ 22 im Raum
    hmClimaSoc          => 60,                                  # Akku-Mindeststand %
    hmClimaSocReading   => "rem_MQTT2_SMART_SHUNT1:data_state_of_charge_shunt_state",
    hmClimaGrid         => 0,                                   # 1 = auch mit Netzstrom
    hmClimaMinOutdoor   => 3,                                   # Netzstrom erst ab dieser Außentemp.
    hmClimaMinRun       => 60,                                  # min Mindestlaufzeit
    hmClimaMinOff       => 60,                                  # min Mindestpause
    hmClimaMaxStarts    => 2,                                   # Starts pro Tag
    hmClimaStopValve    => 10,                                  # Ventilmittel % darunter -> aus (nach Mindestlauf)
    hmClimaPresence     => "irgendwer:anwesend:on",             # Gerät:Reading:Regex für "jemand zu Hause", none = aus
    # --- Stromausfall (kein Netz) ---
    hmOutageGridSensor  => "MQTT2_Wechselrichter1:netzspannung",# Netzspannung am Wechselrichter
    hmOutageGridMin     => 100,                                 # V darunter = Stromausfall
    hmOutageIndexReading => "d_solar:index",                    # Solarindex der vorhandenen Logik
    hmOutageIndexBelow  => -40,                                 # <= Wert = Stromausfall (n_d_solar_index)
    # --- Regel sonne ---
    hmSunForecast       => "Forecast",                          # SolarForecast-Gerät (Today_HourHH_PVforecast)
    hmSunWindow         => "09:00-15:00",                       # Sonnenfenster
    hmSunCheckTime      => "06:00",                             # ab dann Tagesplan erstellen
    hmSunPV             => 8000,                                # Wh PV im Fenster für "sonnig"
    hmSunTempReading    => "rem_DWD:fc0_12_TTT",                # Prognose 12 Uhr
    hmSunMinTemp        => 3,                                   # darunter keine Absenkung
    hmSunStep           => 1,                                   # Stufen Absenkung
    # --- Regel saison ---
    hmSeasonForecast    => "rem_DWD",                           # DWD-Gerät (fc0_Tx/Tn, fc1_Tx/Tn)
    hmSeasonOn          => 12,                                  # Prognose-Tagesmittel darunter -> heizen
    hmSeasonOff         => 16,                                  # darüber -> Sommer
    hmSeasonDays        => 3,                                   # so viele Tage in Folge
    # --- Regel rampe ---
    hmRampMinutes       => 30,                                  # so lange vor dem Profilsprung Zwischenwert
    hmRampMinDelta      => 1.5,                                 # K, kleinere Sprünge nicht abstufen
    hmRampRooms         => "",                                  # leer = alle Thermostate (ohne hmIgnore)
    # --- Regel tag (Nachregelung tagsüber) ---
    hmDayTimes          => "07:00-21:00",                       # Zeitfenster der stündlichen Prüfung
    hmDayValve          => 50,                                  # Ventilmittel % ...
    hmDayMinutes        => 120,                                 # ... seit so vielen Minuten (auch Mindestabstand zwischen Stufen)
    hmDayColdDelta      => 0.8,                                 # K unter Soll gilt als zu kalt
    hmDayColdRooms      => 2,                                   # so viele Räume müssen zu kalt sein
    hmDayMaxSteps       => 2,                                   # höchstens so viele Stufen pro Tag
    # --- Regel frost (Grundtemperatur Heizkreis in Standby) ---
    hmFrostSensor       => "",                                  # Raumsensor Gerät:Reading; leer = Regel aus
    hmFrostModeReading  => "C06.Anlagenmodus_HK1",              # Betriebsart des Heizkreises
    hmFrostOn           => 12,                                  # Raum darunter -> heizen
    hmFrostOff          => 14,                                  # ab hier -> wieder Standby
    hmFrostModeHeat     => "Tag",                               # Wert zum Heizen
    hmFrostModeIdle     => "Standby",                           # Ruhewert
    hmFrostMaxAge       => 120,                                 # min, älterer Sensorwert -> nichts schalten
    hmFrostFailAge      => 1440,                                # min, so lange ohne Wert -> Notbetrieb
    hmFrostModeFail     => "Nacht",                             # Betriebsart im Notbetrieb
);

# ----------------------------------------------------------------------------
# HeatManager_Initialize
#   Registriert die Callback-Funktionen und die Attributliste.
# ----------------------------------------------------------------------------
sub HeatManager_Initialize {
    my ($hash) = @_;

    $hash->{DefFn}   = \&HeatManager_Define;
    $hash->{UndefFn} = \&HeatManager_Undef;
    $hash->{RenameFn} = \&HeatManager_Rename;
    $hash->{SetFn}   = \&HeatManager_Set;
    $hash->{GetFn}   = \&HeatManager_Get;
    $hash->{AttrFn}  = \&HeatManager_Attr;

    $hash->{AttrList} =
          "disable:0,1 "
        . "hmSimulate:1,0 "
        . "hmRules:multiple-strict,curve,standby,klima,ofen,sonne,saison,rampe,tag,frost "
        . "hmLive:multiple-strict,curve,standby,klima,ofen,sonne,saison,rampe,tag,frost "
        . "hmSimOnly "
        . "hmSampleInterval hmNotifyCmd:textField-long hmOutdoorSensor hmFlowSensor "
        # --- Thermostate / Räume ---
        . "hmThermostats hmIgnore hmRoomSensors:textField-long hmCurveRooms "
        # --- Wärmeerzeuger ---
        . "hmHeater hmFineReading hmModeReading "
        # --- curve ---
        . "hmFineMin hmFineMax hmCheckTime hmValveLow hmValveHigh "
        . "hmColdDelta hmColdMinutes hmColdValve hmWarmDelta hmRampIgnore hmHandDelta hmMinSamplesPct "
        # --- standby ---
        . "hmStandbyLow hmStandbyHigh hmStandbyMinTime hmStandbyModeOn hmStandbyModeOff "
        # --- ofen ---
        . "hmOvenSensor hmOvenTileSensor hmOvenBurn hmOvenStore hmOvenTemp hmOvenRooms "
        # --- klima ---
        . "hmClimaRoom hmClimaDevice hmClimaAc hmClimaGate hmClimaAffected hmClimaValve "
        . "hmClimaValveMinutes hmClimaTimes hmClimaSetTemp hmClimaSoc hmClimaSocReading "
        . "hmClimaGrid:0,1 hmClimaMinOutdoor hmClimaMinRun hmClimaMinOff hmClimaMaxStarts "
        . "hmClimaStopValve hmClimaPresence "
        # --- Stromausfall ---
        . "hmOutageGridSensor hmOutageGridMin hmOutageIndexReading hmOutageIndexBelow "
        # --- sonne ---
        . "hmSunForecast hmSunWindow hmSunCheckTime hmSunPV hmSunTempReading hmSunMinTemp hmSunStep "
        # --- saison ---
        . "hmSeasonForecast hmSeasonOn hmSeasonOff hmSeasonDays "
        # --- rampe ---
        . "hmRampMinutes hmRampMinDelta hmRampRooms "
        # --- tag ---
        . "hmDayTimes hmDayValve hmDayMinutes hmDayColdDelta hmDayColdRooms hmDayMaxSteps "
        # --- frost ---
        . "hmFrostSensor hmFrostModeReading hmFrostOn hmFrostOff hmFrostModeHeat hmFrostModeIdle hmFrostMaxAge hmFrostFailAge hmFrostModeFail "
        . $readingFnAttributes;
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_A
#   Attribut lesen, sonst Modul-Default.
# ----------------------------------------------------------------------------
sub HeatManager_A {
    my ($name, $a) = @_;
    return AttrVal($name, $a, $HM_defaults{$a});
}

# ----------------------------------------------------------------------------
# HeatManager_RuleOn
#   Ist die Regel in hmRules aktiv?
# ----------------------------------------------------------------------------
sub HeatManager_RuleOn {
    my ($name, $rule) = @_;
    return (grep { $_ eq $rule } split(/,/, HeatManager_A($name, "hmRules"))) ? 1 : 0;
}

# ----------------------------------------------------------------------------
# HeatManager_Sim
#   Simuliert diese Regel? Ja, wenn hmSimulate 1 und die Regel nicht in
#   hmLive steht. hmSimulate 0 schaltet alle Regeln scharf - außer denen in
#   hmSimOnly (neue Regeln, Default "tag"): die simulieren immer, bis sie in
#   hmLive eingetragen sind.
# ----------------------------------------------------------------------------
sub HeatManager_Sim {
    my ($name, $rule) = @_;
    my $live = (grep { $_ eq $rule } split(/,/, HeatManager_A($name, "hmLive"))) ? 1 : 0;
    return 1 if (!$live && $HM_needLive{$rule});
    return 1 if (!$live && grep { $_ eq $rule } split(/[\s,]+/, HeatManager_A($name, "hmSimOnly") // ""));
    return 0 if (!HeatManager_A($name, "hmSimulate"));
    return $live ? 0 : 1;
}

# ----------------------------------------------------------------------------
# HeatManager_Define
#   define <name> HeatManager
#   Messwerte werden erst nach dem Laden des Statefiles wiederhergestellt,
#   deshalb per Timer (HeatManager_restoreState) und nicht hier.
# ----------------------------------------------------------------------------
sub HeatManager_Define {
    my ($hash, $def) = @_;
    my @a = split('[ \t][ \t]*', $def);

    return "Usage: define <name> HeatManager" if (@a != 2);

    $hash->{VERSION}  = $HM_VERSION;
    $hash->{FVERSION} = "98_HeatManager.pm:v$HM_VERSION";
    $hash->{helper}{samples} //= [];   # Messwerte der letzten 26 h
    $hash->{helper}{desired} //= {};   # letzter bekannter Sollwert je Thermostat

    # Bei defmod/modify die letzte Entscheidung als Status behalten, nur ein
    # neues Gerät zeigt "initialized" (bis v0.6.1 stand danach bis zur
    # nächsten Tagesauswertung immer "initialized" im Status).
    my $last = ReadingsVal($hash->{NAME}, "decision", "");
    readingsSingleUpdate($hash, "state", $last ne "" ? $last : "initialized", 1);
    RemoveInternalTimer($hash);
    InternalTimer(gettimeofday() + 3,  sub { HeatManager_Safe($hash, "Restore", \&HeatManager_restoreState) }, $hash, 0);
    InternalTimer(gettimeofday() + 30, "HeatManager_Sample",       $hash, 0);
    HeatManager_ScheduleCheck($hash);
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Undef
#   delete/rereadcfg: alle eigenen Timer entfernen.
# ----------------------------------------------------------------------------
sub HeatManager_Undef {
    my ($hash) = @_;
    RemoveInternalTimer($hash);
    RemoveInternalTimer("check:"  . $hash->{NAME});
    RemoveInternalTimer("verify:" . $hash->{NAME});
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_RoomTarget
#   Aktueller Sollwert eines Thermostats für die Klima-Abschaltung: zuerst das
#   Reading desiredTemperature (Wochenprofil/auto, also der tatsächlich gültige
#   Wert), dann das gleichnamige Attribut, sonst 20 C. Bis v0.6.1 wurde nur das
#   Attribut gelesen - ohne Attribut galt immer 20 C, auch bei Profil 21 C.
# ----------------------------------------------------------------------------
sub HeatManager_RoomTarget {
    my ($room) = @_;
    for my $v (ReadingsVal($room, "desiredTemperature", ""), AttrVal($room, "desiredTemperature", "")) {
        return $v + 0 if (defined($v) && $v =~ /^\d+(?:\.\d+)?$/);
    }
    return 20;
}

# ----------------------------------------------------------------------------
# HeatManager_Rename
#   rename: Der Tagestimer trägt den Gerätenamen im Argument ("check:<name>").
#   Ohne Neuplanung findet HeatManager_CheckTimer nach einer Umbenennung das
#   Gerät nicht mehr und plant sich auch nicht neu ein - die Tagesauswertung
#   fiele dauerhaft aus. Daher alten Timer entfernen und neu einplanen.
# ----------------------------------------------------------------------------
sub HeatManager_Rename {
    my ($new, $old) = @_;
    my $hash = $defs{$new};
    return undef if (!$hash);
    RemoveInternalTimer("check:$old");
    HeatManager_ScheduleCheck($hash);
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Attr
#   Attribute prüfen; eine neue hmCheckTime plant die Tagesauswertung um.
# ----------------------------------------------------------------------------
sub HeatManager_Attr {
    my ($cmd, $name, $attr, $val) = @_;
    my $hash = $defs{$name};

    if ($cmd eq "set" && $attr =~ /^hm(CheckTime|SunCheckTime)$/) {
        return "$attr: HH:MM erwartet" if ($val !~ /^\d\d:\d\d$/);
    }
    if ($cmd eq "set" && $attr =~ /^hm(SunWindow|ClimaTimes)$/) {
        return "$attr: HH:MM-HH:MM erwartet" if ($val !~ /^\d\d:\d\d-\d\d:\d\d(,\d\d:\d\d-\d\d:\d\d)*$/);
    }
    if ($cmd eq "set" && $attr =~ /^hm(FineMin|FineMax|SampleInterval|ValveLow|ValveHigh|ColdDelta|ColdMinutes|ColdValve|WarmDelta|RampIgnore|MinSamplesPct|StandbyLow|StandbyHigh|StandbyMinTime|OvenBurn|OvenStore|OvenTemp|ClimaValve|ClimaValveMinutes|ClimaSetTemp|ClimaSoc|ClimaMinOutdoor|ClimaMinRun|ClimaMinOff|ClimaMaxStarts|OutageGridMin|OutageIndexBelow|SunPV|SunMinTemp|SunStep|SeasonOn|SeasonOff|SeasonDays)$/) {
        return "$attr: Zahl erwartet" if ($val !~ /^-?\d+(\.\d+)?$/);
    }
    if ($attr eq "hmCheckTime" && $init_done && $hash) {
        HeatManager_ScheduleCheck($hash, $cmd eq "set" ? $val : $HM_defaults{hmCheckTime});
    }
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_restoreState
#   Holt nach einem Neustart die Messwerte aus dem versteckten Reading
#   .samples zurück. Hintergrund: $hash->{helper} schreibt FHEM NICHT ins
#   Statefile, Readings dagegen schon (wie bei PoolControl die Tageslaufzeit).
#   Ohne das bräuchte die Heizkurve nach jedem Neustart wieder einen halben
#   Tag, bis sie entscheiden darf. Genau einmal pro FHEM-Laufzeit.
# ----------------------------------------------------------------------------
sub HeatManager_restoreState {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    return undef if ($hash->{helper}{restoreDone});
    $hash->{helper}{restoreDone} = 1;
    delete $hash->{READINGS}{notfall};      # bis v0.4.1, heißt jetzt powerOutage
    # Nach einem Neustart kommen die Readings erst mit dem Statefile - dann den
    # Status aus der letzten Entscheidung wiederherstellen.
    my $dec = ReadingsVal($name, "decision", "");
    readingsSingleUpdate($hash, "state", $dec, 0)
        if ($dec ne "" && ReadingsVal($name, "state", "") eq "initialized");
    return undef if (@{$hash->{helper}{samples} // []});    # defmod im Betrieb: Speicher ist aktueller

    my $json = ReadingsVal($name, ".samples", "");
    return undef if ($json eq "");
    my $s = eval { JSON::PP->new->decode($json) };
    if (ref($s) ne "ARRAY") {
        Log3($name, 2, "HeatManager $name: .samples nicht lesbar, beginne neu");
        return undef;
    }
    my $now = time();
    $hash->{helper}{samples} = [ grep { $now - $_->{t} < 26 * 3600 } @$s ];
    Log3($name, 3, "HeatManager $name: " . scalar(@{$hash->{helper}{samples}})
                 . " Messwerte nach Neustart übernommen");
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_saveState
#   Messwerte ins versteckte Reading .samples (landet im Statefile). Einmal pro
#   Stunde reicht - verloren geht höchstens die letzte Stunde.
# ----------------------------------------------------------------------------
sub HeatManager_saveState {
    my ($hash) = @_;
    my $now = time();
    return undef if ($now - ($hash->{helper}{lastSave} // 0) < 3600);
    $hash->{helper}{lastSave} = $now;
    readingsSingleUpdate($hash, ".samples", JSON::PP->new->canonical->encode($hash->{helper}{samples}), 0);
    return undef;
}

# ============================================================================
# Messen
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_Thermostats
#   Thermostate laut hmThermostats (devspec) ohne hmIgnore.
# ----------------------------------------------------------------------------
sub HeatManager_Thermostats {
    my ($name) = @_;
    my %ign = map { $_ => 1 } split(/[,\s]+/, HeatManager_A($name, "hmIgnore"));
    return grep { !$ign{$_} && defined($defs{$_}) }
           devspec2array(HeatManager_A($name, "hmThermostats"));
}

# ----------------------------------------------------------------------------
# HeatManager_SensorMap
#   hmRoomSensors "MAX_040549:Mobil5data MAX_0404d9:Mobil1data:temperature"
#   -> { Thermostat => [Gerät, Reading] }
# ----------------------------------------------------------------------------
sub HeatManager_SensorMap {
    my ($name) = @_;
    my %m;
    foreach my $e (split(/[\s,]+/, HeatManager_A($name, "hmRoomSensors"))) {
        my ($t, $d, $r) = split(/:/, $e);
        next if (!$t || !$d);
        $m{$t} = [$d, $r // "temperature"];
    }
    return \%m;
}

# ----------------------------------------------------------------------------
# HeatManager_CurveSet
#   hmCurveRooms als Hash (leer = undef, dann zählen alle Räume). Räume, die
#   absichtlich kühl laufen (Schlafzimmer, Bad mit 12 °C), haben fast immer
#   Ventil 0 und ziehen sonst das Mittel nach unten - die Kurve sänke, obwohl
#   die Wohnräume Wärme brauchen.
# ----------------------------------------------------------------------------
sub HeatManager_CurveSet {
    my ($name) = @_;
    my @r = split(/[\s,]+/, HeatManager_A($name, "hmCurveRooms") // "");
    return @r ? { map { $_ => 1 } @r } : undef;
}

# ----------------------------------------------------------------------------
# HeatManager_SensorVal
#   "Gerät:Reading" lesen und die erste Zahl liefern (Einheiten wie " C" oder
#   " %" werden ignoriert); undef, wenn nicht vorhanden.
# ----------------------------------------------------------------------------
sub HeatManager_SensorVal {
    my ($spec) = @_;
    my ($d, $r) = split(/:/, $spec // "");
    return undef if (!$d || !$r);
    my $v = ReadingsVal($d, $r, undef);
    return (defined($v) && $v =~ /^(-?[\d.]+)/) ? $1 : undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Profile
#   Heutiges Wochenprofil eines MAX-Thermostats aus den Readings
#   weekprofile-<n>-<Tag>-temp/-time (n: 0 = Samstag ... 6 = Freitag).
#   Liefert [[vonMin, bisMin, Temp], ...] oder eine leere Liste.
# ----------------------------------------------------------------------------
sub HeatManager_Profile {
    my ($t, $wday) = @_;
    my $idx = ($wday + 1) % 7;
    my ($rt) = grep { /^weekprofile-$idx-\w+-temp$/ } keys %{$defs{$t}{READINGS} // {}};
    return [] if (!$rt);
    (my $rtime = $rt) =~ s/-temp$/-time/;
    my @temps = split(m{\s*/\s*}, ReadingsVal($t, $rt, ""));
    my @times = split(m{\s*/\s*}, ReadingsVal($t, $rtime, ""));
    my @p;
    for my $i (0 .. $#times) {
        my ($h1, $m1, $h2, $m2) = $times[$i] =~ /(\d+):(\d+)\s*-\s*(\d+):(\d+)/;
        my ($tmp) = ($temps[$i] // "") =~ /(-?\d+(?:\.\d+)?)/;
        next if (!defined($h1) || !defined($tmp));
        push @p, [$h1 * 60 + $m1, $h2 * 60 + $m2, $tmp + 0];
    }
    return \@p;
}

# ----------------------------------------------------------------------------
# HeatManager_ProfileNow
#   Aktueller und nächster Profilabschnitt eines Thermostats sowie die Minuten
#   bis zum nächsten Schaltpunkt: (cur, nxt, left) oder () ohne Profil.
# ----------------------------------------------------------------------------
sub HeatManager_ProfileNow {
    my ($t) = @_;
    my @lt  = localtime(time());
    my $min = $lt[2] * 60 + $lt[1] + $lt[0] / 60;
    my $p   = HeatManager_Profile($t, $lt[6]);
    for my $i (0 .. $#$p) {
        next if (!($p->[$i][0] <= $min && $min < $p->[$i][1]));
        return ($p->[$i], $p->[$i + 1], $p->[$i + 1] ? $p->[$i + 1][0] - $min : undef);
    }
    return ();
}

# ----------------------------------------------------------------------------
# HeatManager_Present
#   Ist jemand zu Hause? hmClimaPresence = Gerät:Reading:Regex. Leer, "none"
#   oder ein unbekanntes Gerät gelten als anwesend (keine Sperre).
# ----------------------------------------------------------------------------
sub HeatManager_Present {
    my ($name) = @_;
    my $s = HeatManager_A($name, "hmClimaPresence") // "";
    return 1 if ($s eq "" || $s eq "none");
    my ($d, $r, $re) = split(/:/, $s, 3);
    return 1 if (!$d || !defined($defs{$d}));
    $r  = "state" if (!defined($r) || $r eq "");
    $re = "on"    if (!defined($re) || $re eq "");
    return (ReadingsVal($d, $r, "") =~ /^(?:$re)$/) ? 1 : 0;
}

# ----------------------------------------------------------------------------
# HeatManager_FlowVal
#   Vorlauftemperatur aus hmFlowSensor; undef, wenn "none", nicht
#   lesbar oder unplausibel (außerhalb 0..120 °C, z. B. 250 bei offenem Fühler).
# ----------------------------------------------------------------------------
sub HeatManager_FlowVal {
    my ($name) = @_;
    my $spec = HeatManager_A($name, "hmFlowSensor") // "";
    return undef if ($spec eq "none");
    my $v = HeatManager_SensorVal($spec);
    return (defined($v) && $v > 0 && $v <= 120) ? $v : undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Sample
#   Messung alle hmSampleInterval Sekunden:
#     1. Ofenregel ausführen und Ofen-/Klima-beeinflusste Räume bestimmen.
#     2. Je Thermostat Ventil und "zu kalt" erfassen. Ausgeblendet werden
#        Thermostate ohne Zahlen-Sollwert (off/on), Aufheizphasen nach einem
#        Sollwertsprung, Räume, die Ofen oder Klima gerade mitheizen, und
#        Räume, die von Hand über das Wochenprofil gedreht wurden ("hand").
#     3. Standby- und Klimaregel aufrufen.
#   Die Heizkurve wertet die gesammelten Messwerte einmal täglich aus.
# ----------------------------------------------------------------------------
sub HeatManager_Sample {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my $iv   = HeatManager_A($name, "hmSampleInterval");
    $iv = 60 if ($iv < 60);
    InternalTimer(gettimeofday() + $iv, "HeatManager_Sample", $hash, 0);   # nächste Messung
    return undef if (IsDisabled($name));
    HeatManager_Safe($hash, "Messung", \&HeatManager_SampleRun);
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Safe
#   Führt eine Timer-Funktion in eval aus. Ein die() in einem InternalTimer-
#   Callback würde sonst FHEM beenden. Fehler landen im Log und im Reading
#   error, das Modul läuft beim nächsten Timer weiter.
# ----------------------------------------------------------------------------
sub HeatManager_Safe {
    my ($hash, $what, $fn, @args) = @_;
    my $name = $hash->{NAME};
    my $ok = eval { $fn->($hash, @args); 1 };
    if (!$ok) {
        my $err = $@ // "unbekannt";
        $err =~ s/\s+$//;
        Log3($name, 1, "HeatManager $name: Fehler in $what: $err");
        readingsSingleUpdate($hash, "error", "$what: $err", 1);
    }
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_SampleRun
#   Eigentliche Messung (siehe HeatManager_Sample).
# ----------------------------------------------------------------------------
sub HeatManager_SampleRun {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    HeatManager_restoreState($hash);       # falls der Timer dafür noch nicht lief

    my $now  = time();
    my $smap = HeatManager_SensorMap($name);
    my $ramp = HeatManager_A($name, "hmRampIgnore") * 60;
    my $cd   = HeatManager_A($name, "hmColdDelta");
    my $cv   = HeatManager_A($name, "hmColdValve");
    my $wd   = HeatManager_A($name, "hmWarmDelta");
    my (%valve, %cold, %warm, %ramp, %excl);
    my ($sum, $n) = (0, 0);

    # 1. Ofen und Klima schließen Ventile künstlich -> Räume nicht für die Kurve werten
    my $oven = HeatManager_RuleOn($name, "ofen") ? HeatManager_Oven($hash) : "aus";
    if ($oven ne "aus") {
        $excl{$_} = "ofen" for split(/[\s,]+/, HeatManager_A($name, "hmOvenRooms"));
    }
    my $ac     = HeatManager_A($name, "hmClimaAc");
    my $acHeat = ReadingsVal($ac, "power", "Off") eq "On" && ReadingsVal($ac, "mode", "") =~ /heat/i;
    if ($acHeat) {
        $excl{$_} = "klima" for split(/[\s,]+/, HeatManager_A($name, "hmClimaAffected"));
    }

    # 2. Thermostate
    foreach my $t (HeatManager_Thermostats($name)) {
        my $des = ReadingsVal($t, "desiredTemperature", "off");
        my $v   = ReadingsVal($t, "valveposition", undef);
        next if (!defined($v) || $v !~ /^[\d.]+$/);

        # Sollwertsprung merken (Wochenplan) -> danach Aufheizphase ausblenden
        my $old = $hash->{helper}{desired}{$t};
        if (!defined($old) || $old ne $des) {
            $hash->{helper}{desired}{$t} = $des;
            $hash->{helper}{desiredChange}{$t} = $now if (defined($old));
        }

        $sum += $v; $n++;                                  # für das Standby-Mittel
        $hash->{helper}{valveNow}{$t} = $v;                # aktueller Wert für die Klima-Regel

        next if ($des !~ /^[\d.]+$/);                      # off/on: keine Bewertung
        next if ($excl{$t});                               # Ofen/Klima heizt mit
        if (HeatManager_HandHigh($name, $t, $des)) {       # von Hand hochgedreht (v0.11.0)
            $excl{$t} = "hand";                            # gilt auch für rampe und tag
            next;
        }
        if (($now - ($hash->{helper}{desiredChange}{$t} // 0)) < $ramp) {
            $ramp{$t} = 1;                                 # Aufheizphase
            next;
        }
        $valve{$t} = $v;                                   # zählt für die Heizkurve

        # "zu kalt" nur mit echtem Raumsensor - der MAX-Fühler sitzt am Heizkörper.
        # Und nur, wenn das Ventil weit offen ist (hmColdValve, v0.12.0): hält das
        # Thermostat das Ventil fast zu, weil sein Fühler am Heizkörper wärmer misst
        # als der Raumsensor, hilft mehr Vorlauf nicht - das ist kein Fall für die Kurve.
        if ($smap->{$t}) {
            my $temp = ReadingsVal($smap->{$t}[0], $smap->{$t}[1], undef);
            $cold{$t} = ($temp < $des - $cd && $v >= $cv) ? 1 : 0
                if (defined($temp) && $temp =~ /^-?[\d.]+$/);
            # Raum laut Raumsensor schon auf/über Soll (hmWarmDelta, v0.13.0): das Ventil
            # steht dann nur offen, weil der Fühler am Heizkörper kühler misst (z. B. Stunden
            # nach dem Ofen) - kein Wärmebedarf, zählt nicht für hmValveHigh.
            $warm{$t} = 1
                if (defined($temp) && $temp =~ /^-?[\d.]+$/ && $temp >= $des + $wd);
        }
    }
    # Mittel über ALLE Thermostate (auch ausgeblendete) - Grundlage für Standby
    my $avg = $n ? $sum / $n : 0;

    # Vorlauftemperatur - nur Information, fließt in keine Entscheidung ein.
    # Werte außerhalb 0..120 °C (z. B. 250 = Fühler nicht angeschlossen) verwerfen.
    my $flow = HeatManager_FlowVal($name);

    my $smp = { t => $now, valve => \%valve, cold => \%cold };
    $smp->{warm} = \%warm if (%warm);
    $smp->{flow} = $flow + 0 if (defined($flow));
    push @{$hash->{helper}{samples}}, $smp;
    @{$hash->{helper}{samples}} = grep { $now - $_->{t} < 26 * 3600 } @{$hash->{helper}{samples}};
    HeatManager_saveState($hash);

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "valve_avg_now",  sprintf("%.1f", $avg));
    readingsBulkUpdate($hash, "ramp_rooms",     join(",", sort keys %ramp) || "none");
    readingsBulkUpdate($hash, "excluded_rooms", join(",", map { "$_:$excl{$_}" } sort keys %excl) || "none");
    readingsBulkUpdate($hash, "flow_now",       defined($flow) ? sprintf("%.1f", $flow) : "?")
        if (HeatManager_A($name, "hmFlowSensor") !~ /^(none)?$/);
    readingsEndUpdate($hash, 1);

    # 3. laufende Regeln
    HeatManager_Rampe($hash, \%excl) if (HeatManager_RuleOn($name, "rampe"));
    HeatManager_SunTick($hash)       if (HeatManager_RuleOn($name, "sonne"));
    HeatManager_Standby($hash, $avg) if (HeatManager_RuleOn($name, "standby"));
    HeatManager_Clima($hash, $hash->{helper}{valveNow}{HeatManager_A($name, "hmClimaRoom")})
        if (HeatManager_RuleOn($name, "klima"));
    HeatManager_Day($hash, \%excl, \%ramp, $oven, $acHeat) if (HeatManager_RuleOn($name, "tag"));
    HeatManager_Frost($hash)         if (HeatManager_RuleOn($name, "frost"));
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_HandHigh
#   Wurde das Soll eines Thermostats von Hand über das Wochenprofil gedreht
#   (Bad kurz auf 25 °C, Kind am Drehrad, Boost)? Dann zählt der Raum weder als
#   "zu kalt" noch für das Ventilmittel - sonst hebt ein einmaliges Hochdrehen
#   die Heizkurve für alle an (08.11.2026: Bad 25 °C -> Feineinstellung +1).
#   Maßstab ist der aktuelle Profilwert; steht der nächste Schaltpunkt
#   innerhalb hmRampMinutes an und liegt höher, dieser (die Regel rampe setzt
#   nur Zwischenwerte darunter). Ohne Profil keine Bewertung. hmHandDelta 0
#   schaltet die Prüfung ab.
# ----------------------------------------------------------------------------
sub HeatManager_HandHigh {
    my ($name, $t, $des) = @_;
    my $d = HeatManager_A($name, "hmHandDelta");
    return 0 if (!defined($d) || $d !~ /^\d+(?:\.\d+)?$/ || $d <= 0);
    return 1 if (ReadingsVal($t, "mode", "") eq "boost");
    my ($cur, $nxt, $left) = HeatManager_ProfileNow($t);
    return 0 if (!$cur);
    my $p = $cur->[2];
    $p = $nxt->[2] if ($nxt && defined($left) && $left <= HeatManager_A($name, "hmRampMinutes") && $nxt->[2] > $p);
    return ($des > $p + $d + 1e-9) ? 1 : 0;
}

# ============================================================================
# Regel rampe
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_Rampe
#   Steht im heutigen Profil eines Thermostats in hmRampMinutes ein Sprung um
#   mindestens hmRampMinDelta nach oben an, wird der Mittelwert (0,5er Raster)
#   mit "desiredTemperature auto <Wert>" gesetzt. Nur Thermostate im
#   Automatikbetrieb, deren Soll gerade dem Profil entspricht (nicht von Hand,
#   Ofen, Klima oder Abwesenheit verstellt). Einmal je Schaltpunkt und Tag;
#   mehrere Befehle gehen im Abstand von 15 s raus (Funk-Sendekontingent).
# ----------------------------------------------------------------------------
sub HeatManager_Rampe {
    my ($hash, $excl) = @_;
    my $name  = $hash->{NAME};
    my @lt    = localtime(time());
    my $day   = sprintf("%04d-%02d-%02d", $lt[5] + 1900, $lt[4] + 1, $lt[3]);
    my $ahead = HeatManager_A($name, "hmRampMinutes");
    my $minD  = HeatManager_A($name, "hmRampMinDelta");
    my @rooms = HeatManager_A($name, "hmRampRooms") ne ""
              ? split(/[\s,]+/, HeatManager_A($name, "hmRampRooms"))
              : HeatManager_Thermostats($name);
    my $sent  = $hash->{helper}{rampSent} //= {};
    delete $sent->{$_} for (grep { index($_, " $day ") < 0 } keys %$sent);

    foreach my $t (@rooms) {
        next if (!defined($defs{$t}) || $excl->{$t});
        next if (ReadingsVal($t, "mode", "") ne "auto");
        my ($cur, $nxt, $left) = HeatManager_ProfileNow($t);
        next if (!$cur || !$nxt || !defined($left) || $left <= 0 || $left > $ahead);
        next if ($nxt->[2] - $cur->[2] < $minD);
        my $des = ReadingsVal($t, "desiredTemperature", "");
        next if ($des !~ /^\d+(?:\.\d+)?$/ || abs($des - $cur->[2]) > 0.05);
        my $key = "$t $day $nxt->[0]";
        next if ($sent->{$key});
        $sent->{$key} = 1;
        my $mid = sprintf("%.1f", int($cur->[2] + $nxt->[2] + 0.5) / 2);
        my $at  = sprintf("%02d:%02d", int($nxt->[0] / 60), $nxt->[0] % 60);
        push @{$hash->{helper}{rampQueue}}, ["set $t desiredTemperature auto $mid",
                                             sprintf("%s %.1f -> %s (Profil %.1f um %s)", $t, $cur->[2], $mid, $nxt->[2], $at)];
    }
    HeatManager_RampeQueue($hash) if (@{$hash->{helper}{rampQueue} // []} && !$hash->{helper}{rampBusy});
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_RampeQueue
#   Sendet den nächsten Zwischenwert der Warteschlange, danach alle 15 s den
#   nächsten.
# ----------------------------------------------------------------------------
sub HeatManager_RampeQueue {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my $e = shift @{$hash->{helper}{rampQueue} // []};
    if (!$e) { delete $hash->{helper}{rampBusy}; return undef; }
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "rampe_info", $e->[1]);
    readingsBulkUpdate($hash, "rampe_today", ReadingsVal($name, "rampe_today_day", "") eq substr(FmtDateTime(time()), 0, 10)
                                             ? ReadingsVal($name, "rampe_today", 0) + 1 : 1);
    readingsBulkUpdate($hash, "rampe_today_day", substr(FmtDateTime(time()), 0, 10));
    readingsEndUpdate($hash, 1);
    HeatManager_Safe($hash, "Rampe", sub { HeatManager_Do($_[0], $e->[0], "rampe", undef); });
    if (@{$hash->{helper}{rampQueue}}) {
        $hash->{helper}{rampBusy} = 1;
        InternalTimer(gettimeofday() + 15, "HeatManager_RampeQueue", $hash, 0);
    } else {
        delete $hash->{helper}{rampBusy};
    }
    return undef;
}

# ============================================================================
# Regel tag (Nachregelung tagsüber)
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_DayCold
#   Räume, die jetzt mindestens hmDayColdDelta unter ihrem Soll liegen.
#   Gemessen mit dem Raumsensor (hmRoomSensors), sonst mit dem Fühler des
#   Thermostats - der sitzt am Heizkörper und misst eher zu warm, ein "zu kalt"
#   von dort ist also eher zu vorsichtig als zu früh. Ausgenommen: Räume ohne
#   Zahlen-Sollwert, in der Aufheizphase und solche, die Ofen/Klima mitheizen.
#   Liefert eine Liste "Thermostat ist/soll".
# ----------------------------------------------------------------------------
sub HeatManager_DayCold {
    my ($name, $excl, $ramp) = @_;
    my $smap = HeatManager_SensorMap($name);
    my $cd   = HeatManager_A($name, "hmDayColdDelta");
    my @cold;
    foreach my $t (HeatManager_Thermostats($name)) {
        next if ($excl->{$t} || $ramp->{$t});
        my $des = ReadingsVal($t, "desiredTemperature", "off");
        next if ($des !~ /^\d+(?:\.\d+)?$/);
        my $temp = $smap->{$t}
                 ? ReadingsVal($smap->{$t}[0], $smap->{$t}[1], undef)
                 : ReadingsVal($t, "temperature", undef);
        next if (!defined($temp) || $temp !~ /^-?\d+(?:\.\d+)?$/);
        push @cold, sprintf("%s %.1f/%.1f", $t, $temp, $des) if ($temp <= $des - $cd + 1e-9);
    }
    return @cold;
}

# ----------------------------------------------------------------------------
# HeatManager_Day
#   Stündlich (aus der Messung) im Fenster hmDayTimes: Ventile seit
#   hmDayMinutes überwiegend (80 % der Messungen) über hmDayValve und
#   mindestens hmDayColdRooms Räume zu kalt -> Feineinstellung +1.
#   Höchstens hmDayMaxSteps Stufen pro Tag, Abstand zwischen zwei Stufen
#   mindestens hmDayMinutes. Nur nach oben; das Absenken bleibt der
#   Tagesauswertung (curve) überlassen, damit tagsüber nichts pendelt.
#   Readings: day_info, day_valve, day_cold, day_steps_today/_day, day_last_step.
# ----------------------------------------------------------------------------
sub HeatManager_Day {
    my ($hash, $excl, $ramp, $oven, $acHeat) = @_;
    my $name = $hash->{NAME};
    my $now  = time();
    return undef if ($now - ($hash->{helper}{dayCheck} // 0) < 3600 - 30);   # stündlich
    $hash->{helper}{dayCheck} = $now;

    my $heater = HeatManager_A($name, "hmHeater");
    my $rd     = HeatManager_A($name, "hmFineReading");
    my $cur    = ReadingsVal($heater, $rd, undef);
    my @lt     = localtime($now);
    my $day    = sprintf("%04d-%02d-%02d", $lt[5] + 1900, $lt[4] + 1, $lt[3]);
    my $steps  = ReadingsVal($name, "day_steps_day", "") eq $day ? ReadingsVal($name, "day_steps_today", 0) : 0;
    my $win    = HeatManager_A($name, "hmDayMinutes") * 60;
    my $iv     = HeatManager_A($name, "hmSampleInterval");
    $iv = 60 if ($iv < 60);
    my $thr    = HeatManager_A($name, "hmDayValve");

    # Ventile: Mittel je Messung über die gewerteten Räume
    my ($tot, $hi, $sum) = (0, 0, 0);
    foreach my $smp (grep { $now - $_->{t} <= $win } @{$hash->{helper}{samples} // []}) {
        my $cset = HeatManager_CurveSet($name);
        my @v = map { $smp->{valve}{$_} } grep { !$cset || $cset->{$_} } keys %{$smp->{valve} // {}};
        next if (!@v);
        my $a = 0; $a += $_ for @v; $a /= @v;
        $tot++; $sum += $a; $hi++ if ($a >= $thr);
    }
    my $mean = $tot ? $sum / $tot : 0;
    my @cold = HeatManager_DayCold($name, $excl, $ramp);

    my $info;
    if (!HeatManager_InWindow(HeatManager_A($name, "hmDayTimes"))) {
        $info = "außerhalb " . HeatManager_A($name, "hmDayTimes");
    } elsif (!HeatManager_Present($name)) {
        $info = "niemand zu Hause";
    } elsif (ReadingsVal($heater, "HumanAccess", "none") ne "none") {
        $info = "Regler wird bedient";
    } elsif (ReadingsVal($heater, HeatManager_A($name, "hmModeReading"), "") eq HeatManager_A($name, "hmStandbyModeOn")) {
        $info = "Heizkreis im Standby";
    } elsif (($oven // "aus") ne "aus") {
        $info = "Ofen $oven";
    } elsif ($acHeat) {
        $info = "Klima heizt";
    } elsif (ReadingsVal($name, "sun_active", "off") eq "on") {
        $info = "Sonnenabsenkung aktiv";
    } elsif (HeatManager_PowerOutage($name)) {
        $info = "Stromausfall";
    } elsif (!defined($cur) || $cur !~ /^-?\d+$/) {
        $info = "Feineinstellung $heater:$rd nicht lesbar";
    } elsif ($tot < 0.8 * $win / $iv) {
        $info = sprintf("zu wenig Messwerte (%d)", $tot);
    } elsif ($hi < 0.8 * $tot) {
        $info = sprintf("ok, Ventile %.0f %% (Schwelle %s %%)", $mean, $thr);
    } elsif (@cold < HeatManager_A($name, "hmDayColdRooms")) {
        $info = sprintf("Ventile %.0f %%, aber nur %d Raum zu kalt", $mean, scalar(@cold));
    } elsif ($steps >= HeatManager_A($name, "hmDayMaxSteps")) {
        $info = "Tageslimit $steps Stufen erreicht";
    } elsif ($now - ReadingsVal($name, "day_last_step", 0) < $win) {
        $info = "wartet nach der letzten Stufe";
    } elsif ($cur >= HeatManager_A($name, "hmFineMax")) {
        $info = "Grenze hmFineMax erreicht";
    }

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "day_valve", sprintf("%.1f", $mean));
    readingsBulkUpdate($hash, "day_cold",  @cold ? join(", ", @cold) : "none");
    readingsBulkUpdate($hash, "day_info",  sprintf("%02d:%02d %s", $lt[2], $lt[1], $info)) if (defined($info));
    readingsEndUpdate($hash, 1);
    return undef if (defined($info));

    my $target = $cur + 1;
    my $why    = sprintf("Ventile %.0f %% seit %d min, zu kalt: %s", $mean, $win / 60, join(", ", @cold));
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "day_info",        sprintf("%02d:%02d %s %s -> %s (%s)", $lt[2], $lt[1], $rd, $cur, $target, $why));
    readingsBulkUpdate($hash, "day_steps_today", $steps + 1);
    readingsBulkUpdate($hash, "day_steps_day",   $day);
    readingsBulkUpdate($hash, "day_last_step",   $now);
    readingsEndUpdate($hash, 1);
    HeatManager_Do($hash, "set $heater $rd $target", "tag", "Heizkurve tagsueber $rd $cur -> $target ($why)");
    HeatManager_VerifyLater($hash, $heater, $rd, $target, 1) if (!HeatManager_Sim($name, "tag"));
    return undef;
}

# ============================================================================
# Regel standby
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_Standby
#   Heizkreis in Standby, wenn das Ventilmittel unter hmStandbyLow fällt;
#   zurück in Betrieb erst über hmStandbyHigh. Jeder Zustand bleibt mindestens
#   hmStandbyMinTime. Ausgangszustand ist der aktuelle Modus am Wärmeerzeuger.
# ----------------------------------------------------------------------------
sub HeatManager_Standby {
    my ($hash, $avg) = @_;
    my $name   = $hash->{NAME};
    my $heater = HeatManager_A($name, "hmHeater");
    my $rd     = HeatManager_A($name, "hmModeReading");
    my $on     = HeatManager_A($name, "hmStandbyModeOn");
    my $off    = HeatManager_A($name, "hmStandbyModeOff");
    my $cur    = ReadingsVal($heater, $rd, "");
    my $want   = ReadingsVal($name, "standby_target", $cur eq $on ? $on : $off);
    my $since  = ReadingsVal($name, "standby_since", 0);
    my $minT   = HeatManager_A($name, "hmStandbyMinTime") * 60;
    my $now    = time();

    # Zielzustand mit Hysterese
    my $new = $want;
    if ($want ne $on && $avg < HeatManager_A($name, "hmStandbyLow")) {
        $new = $on;
    } elsif ($want eq $on && $avg > HeatManager_A($name, "hmStandbyHigh")) {
        $new = $off;
    }
    return undef if ($new eq $want);                        # nichts zu tun
    if (($now - $since) < $minT) {                          # zu früh nach dem letzten Wechsel
        readingsSingleUpdate($hash, "standby_info", "Wechsel nach $new wartet (Mindestzeit)", 1);
        return undef;
    }
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "standby_target", $new);
    readingsBulkUpdate($hash, "standby_since",  $now);
    readingsBulkUpdate($hash, "standby_info",   sprintf("%s bei Ventilen %.1f %%", $new, $avg));
    readingsEndUpdate($hash, 1);
    HeatManager_Do($hash, "set $heater $rd $new", "standby");
    return undef;
}

# ============================================================================
# Regel frost
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_Frost
#   Grundtemperatur für einen Heizkreis, der sonst in Standby steht. Zustand
#   in Readings (frost_state aus|heizt), damit er einen Neustart übersteht.
#   Einschalten nur aus hmFrostModeIdle; zurückschalten nur, wenn die Regel
#   selbst eingeschaltet hat und am Regler noch hmFrostModeHeat steht. Hat
#   jemand inzwischen von Hand umgestellt, gibt die Regel den Heizkreis frei.
#   Sensorausfall: ab hmFrostMaxAge nur melden; ab hmFrostFailAge Notbetrieb
#   (hmFrostModeFail, frost_state notbetrieb) - nur aus hmFrostModeIdle oder
#   hmFrostModeHeat, also nicht über eine Betriebsart von Hand. Liefert der
#   Sensor wieder, entscheidet die Regel neu (unter hmFrostOff -> heizen,
#   sonst Ruhe), sofern noch hmFrostModeFail steht.
# ----------------------------------------------------------------------------
sub HeatManager_Frost {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my $spec = HeatManager_A($name, "hmFrostSensor");
    return undef if (!$spec || $spec eq "none");

    my $heater = HeatManager_A($name, "hmHeater");
    my $rd     = HeatManager_A($name, "hmFrostModeReading");
    my $heat   = HeatManager_A($name, "hmFrostModeHeat");
    my $idle   = HeatManager_A($name, "hmFrostModeIdle");
    my $on     = HeatManager_A($name, "hmFrostOn");
    my $off    = HeatManager_A($name, "hmFrostOff");
    my $cur    = ReadingsVal($heater, $rd, "");
    my $state  = ReadingsVal($name, "frost_state", "aus");
    my $now    = time();

    # Sensor prüfen: Wert vorhanden und nicht zu alt
    my ($d, $r) = split(/:/, $spec);
    my $temp = HeatManager_SensorVal($spec);
    my $age  = ($d && $r) ? ReadingsAge($d, $r, undef) : undef;
    my $fail = HeatManager_A($name, "hmFrostModeFail");
    if (!defined($temp) || !defined($age) || $age > HeatManager_A($name, "hmFrostMaxAge") * 60) {
        # Ohne Zeitstempel (Reading fehlt) zählt die Zeit seit der ersten Feststellung
        my $ss = ReadingsVal($name, "frost_stale_since", 0);
        if (!$ss) {
            $ss = defined($age) ? $now - $age : $now;
            readingsSingleUpdate($hash, "frost_stale_since", $ss, 1);
        }
        my $stale = defined($age) ? $age : $now - $ss;
        my $info = sprintf("Sensor %s seit %d min ohne Wert", $spec, $stale / 60);

        # Notbetrieb nach hmFrostFailAge - nicht über eine Betriebsart von Hand
        if ($stale > HeatManager_A($name, "hmFrostFailAge") * 60 && $state ne "notbetrieb") {
            if ($cur eq $idle || $cur eq $heat || HeatManager_Sim($name, "frost")) {
                readingsBeginUpdate($hash);
                readingsBulkUpdate($hash, "frost_state", "notbetrieb");
                readingsBulkUpdate($hash, "frost_since", $now);
                readingsBulkUpdate($hash, "frost_info",  "$info - Notbetrieb $fail");
                readingsEndUpdate($hash, 1);
                HeatManager_Do($hash, "set $heater $rd $fail", "frost",
                    "Frostschutz: $info, $rd auf $fail (Notbetrieb)");
                return undef;
            }
            $info .= ", $rd steht von Hand auf $cur";
        }
        $info .= $state eq "notbetrieb" ? " - Notbetrieb $fail" : " - nichts geschaltet";
        readingsSingleUpdate($hash, "frost_info", $info, 1);
        if ($now - ReadingsVal($name, "frost_warned", 0) >= 6 * 3600) {
            readingsSingleUpdate($hash, "frost_warned", $now, 1);
            HeatManager_Notify($hash, "HeatManager frost: $info");
        }
        return undef;
    }
    readingsSingleUpdate($hash, "frost_stale_since", 0, 1) if (ReadingsVal($name, "frost_stale_since", 0));
    readingsSingleUpdate($hash, "frost_temp", sprintf("%.1f", $temp), 1);

    # Sensor liefert wieder: Notbetrieb beenden
    if ($state eq "notbetrieb") {
        if ($cur ne $fail && !HeatManager_Sim($name, "frost")) {
            readingsBeginUpdate($hash);
            readingsBulkUpdate($hash, "frost_state", "aus");
            readingsBulkUpdate($hash, "frost_info",
                sprintf("Sensor wieder da (%.1f C), %s steht von Hand auf %s - bleibt so", $temp, $rd, $cur));
            readingsEndUpdate($hash, 1);
            return undef;
        }
        my ($st, $mode) = $temp < $off ? ("heizt", $heat) : ("aus", $idle);
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "frost_state", $st);
        readingsBulkUpdate($hash, "frost_since", $now);
        readingsBulkUpdate($hash, "frost_info",  sprintf("Sensor wieder da, %s bei %.1f C", $mode, $temp));
        readingsEndUpdate($hash, 1);
        HeatManager_Do($hash, "set $heater $rd $mode", "frost",
            sprintf("Frostschutz: Sensor wieder da (%.1f C), %s auf %s", $temp, $rd, $mode));
        return undef;
    }

    if ($state ne "heizt" && $temp < $on) {
        if ($cur ne $idle) {
            readingsSingleUpdate($hash, "frost_info",
                sprintf("%.1f C unter %s, aber %s steht auf %s - nichts geschaltet", $temp, $on, $rd, $cur), 1);
            return undef;
        }
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "frost_state", "heizt");
        readingsBulkUpdate($hash, "frost_since", $now);
        readingsBulkUpdate($hash, "frost_info",  sprintf("%s bei %.1f C (unter %s)", $heat, $temp, $on));
        readingsEndUpdate($hash, 1);
        HeatManager_Do($hash, "set $heater $rd $heat", "frost",
            sprintf("Frostschutz: %s auf %s, Raum %.1f C", $rd, $heat, $temp));
    } elsif ($state eq "heizt" && $temp >= $off) {
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "frost_state", "aus");
        readingsBulkUpdate($hash, "frost_since", $now);
        if ($cur ne $heat && !HeatManager_Sim($name, "frost")) {
            readingsBulkUpdate($hash, "frost_info",
                sprintf("%.1f C erreicht, %s steht von Hand auf %s - bleibt so", $temp, $rd, $cur));
            readingsEndUpdate($hash, 1);
            return undef;
        }
        readingsBulkUpdate($hash, "frost_info", sprintf("%s bei %.1f C (ab %s)", $idle, $temp, $off));
        readingsEndUpdate($hash, 1);
        HeatManager_Do($hash, "set $heater $rd $idle", "frost",
            sprintf("Frostschutz: %s zurück auf %s, Raum %.1f C", $rd, $idle, $temp));
    }
    return undef;
}

# ============================================================================
# Regel curve
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_ScheduleCheck
#   Nächsten Termin der Tagesauswertung setzen (heute oder morgen).
# ----------------------------------------------------------------------------
sub HeatManager_ScheduleCheck {
    my ($hash, $time) = @_;
    my $name = $hash->{NAME};
    $time //= HeatManager_A($name, "hmCheckTime");
    my ($h, $m) = split(/:/, $time);
    my @lt   = localtime(time());
    my $next = Time::Local::timelocal(0, $m, $h, $lt[3], $lt[4], $lt[5]);
    $next += 86400 if ($next <= time() + 5);
    RemoveInternalTimer("check:$name");
    InternalTimer($next, "HeatManager_CheckTimer", "check:$name", 0);
    readingsSingleUpdate($hash, "next_check", FmtDateTime($next), 0);
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_CheckTimer
#   Timer der Tagesauswertung: neu planen, dann auswerten.
# ----------------------------------------------------------------------------
sub HeatManager_CheckTimer {
    my ($arg) = @_;
    my (undef, $name) = split(/:/, $arg, 2);
    my $hash = $defs{$name};
    return undef if (!$hash);
    HeatManager_ScheduleCheck($hash);
    return undef if (IsDisabled($name));
    HeatManager_Safe($hash, "Heizkurve", \&HeatManager_Curve) if (HeatManager_RuleOn($name, "curve"));
    HeatManager_Safe($hash, "Saison",    \&HeatManager_Season) if (HeatManager_RuleOn($name, "saison"));
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Evaluate
#   Wertet die Messwerte der letzten 24 h aus und liefert die Entscheidung
#   (step +1 / -1 / 0) samt Begründung. Schaltet nichts.
#   Reihenfolge = Priorität: erst Datenlage, dann Komfort (+1), dann Sparen (-1).
# ----------------------------------------------------------------------------
sub HeatManager_Evaluate {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my $now  = time();
    my @s    = grep { $now - $_->{t} <= 24 * 3600 } @{$hash->{helper}{samples}};
    my $iv   = HeatManager_A($name, "hmSampleInterval");
    my $expected = 24 * 3600 / ($iv < 60 ? 60 : $iv);

    # Summen je Raum: Ventil und Minuten "zu kalt"
    my (%vsum, %vn, %cmin, %hsum);
    foreach my $smp (@s) {
        foreach my $t (keys %{$smp->{valve}}) {
            $vsum{$t} += $smp->{valve}{$t}; $vn{$t}++;
            # für hmValveHigh: Zeiten, in denen der Raum laut Raumsensor warm genug war, zählen als 0 (v0.13.0)
            $hsum{$t} += ($smp->{warm} && $smp->{warm}{$t}) ? 0 : $smp->{valve}{$t};
        }
        foreach my $t (keys %{$smp->{cold}})  { $cmin{$t} += $smp->{cold}{$t} * $iv / 60; }
    }
    # Mittel je Raum, dann über alle Räume; dazu Raum mit höchstem Ventil
    # und Raum, der am längsten zu kalt war
    my %vavg = map { $_ => $vsum{$_} / $vn{$_} } keys %vsum;
    my %havg = map { $_ => $hsum{$_} / $vn{$_} } keys %vsum;      # Ventilmittel ohne "warm"-Zeiten
    my $cset = HeatManager_CurveSet($name);                # hmCurveRooms (v0.9.0)
    my ($all, $cnt) = (0, 0);
    foreach (keys %vavg) { next if ($cset && !$cset->{$_}); $all += $vavg{$_}; $cnt++; }
    my $avg = $cnt ? $all / $cnt : 0;
    my ($maxRoom)  = sort { $havg{$b} <=> $havg{$a} } keys %havg;
    my ($coldRoom) = sort { $cmin{$b} <=> $cmin{$a} } keys %cmin;
    my $coldMin = $coldRoom ? $cmin{$coldRoom} : 0;

    # Vorlauf (nur Anzeige): Mittel, Minimum, Maximum der letzten 24 h
    my @flow = map { $_->{flow} } grep { defined($_->{flow}) } @s;
    my ($fsum, $fmin, $fmax) = (0, undef, undef);
    foreach (@flow) {
        $fsum += $_;
        $fmin = $_ if (!defined($fmin) || $_ < $fmin);
        $fmax = $_ if (!defined($fmax) || $_ > $fmax);
    }

    my %r = (
        samples   => scalar(@s),
        samplePct => $expected ? int(100 * @s / $expected) : 0,
        valveAvg  => $avg,
        maxRoom   => $maxRoom // "",
        maxValve  => $maxRoom ? $havg{$maxRoom} : 0,
        coldRoom  => $coldMin > 0 ? $coldRoom : "",
        coldMin   => $coldMin,
        flowAvg   => @flow ? $fsum / @flow : undef,
        flowMin   => $fmin,
        flowMax   => $fmax,
        step      => 0,
        reason    => "",
    );
    if ($r{samplePct} < HeatManager_A($name, "hmMinSamplesPct")) {
        $r{reason} = "zu wenig Messwerte ($r{samplePct} %)";
    } elsif ($cnt == 0) {
        $r{reason} = "keine Thermostate im Heizbetrieb";
    } elsif ($coldMin >= HeatManager_A($name, "hmColdMinutes")) {
        $r{step} = 1;  $r{reason} = sprintf("%s %d min zu kalt", $coldRoom, $coldMin);
    } elsif ($r{maxValve} >= HeatManager_A($name, "hmValveHigh")) {
        $r{step} = 1;  $r{reason} = sprintf("%s Ventil im Mittel %.0f %%", $maxRoom, $r{maxValve});
    } elsif ($avg < HeatManager_A($name, "hmValveLow") && $coldMin == 0) {
        $r{step} = -1; $r{reason} = sprintf("Ventile im Mittel %.1f %%, kein Raum zu kalt", $avg);
    } else {
        $r{reason} = sprintf("im Zielbereich (Ventile %.1f %%)", $avg);
    }
    return \%r;
}

# ----------------------------------------------------------------------------
# HeatManager_Curve
#   Entscheidung anwenden: Ziel innerhalb hmFineMin/hmFineMax setzen, Readings
#   schreiben und - außer in der Simulation - die Übernahme am Regler prüfen.
#   $manual = 1 bei "set evaluate".
# ----------------------------------------------------------------------------
sub HeatManager_Curve {
    my ($hash, $manual) = @_;
    my $name   = $hash->{NAME};
    my $heater = HeatManager_A($name, "hmHeater");
    my $rd     = HeatManager_A($name, "hmFineReading");
    my $cur    = ReadingsVal($heater, $rd, undef);
    my $e      = HeatManager_Evaluate($hash);

    my $target = (defined($cur) && $cur =~ /^-?\d+$/) ? $cur : undef;
    my $info   = $e->{reason};
    if (!defined($target)) {
        $info = "Feineinstellung $heater:$rd nicht lesbar";
    } elsif ($e->{step}) {
        my $t = $target + $e->{step};
        my ($mn, $mx) = (HeatManager_A($name, "hmFineMin"), HeatManager_A($name, "hmFineMax"));
        $t = $mn if ($t < $mn);
        $t = $mx if ($t > $mx);
        $info .= " -> Grenze erreicht" if ($t == $target);
        $target = $t;
    }
    # Vorlauf zur Einordnung anhängen (ändert die Entscheidung nicht)
    $info .= sprintf(", Vorlauf Ø %.0f °C (%.0f-%.0f)", $e->{flowAvg}, $e->{flowMin}, $e->{flowMax})
        if (defined($e->{flowAvg}));

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "valve_avg_24h",  sprintf("%.1f", $e->{valveAvg}));
    readingsBulkUpdate($hash, "valve_max_room", $e->{maxRoom} ? sprintf("%s:%.0f", $e->{maxRoom}, $e->{maxValve}) : "none");
    readingsBulkUpdate($hash, "cold_room",      $e->{coldRoom} ? sprintf("%s:%d", $e->{coldRoom}, $e->{coldMin}) : "none");
    readingsBulkUpdate($hash, "samples_24h",    "$e->{samples} ($e->{samplePct} %)");
    if (defined($e->{flowAvg})) {
        readingsBulkUpdate($hash, "flow_avg_24h", sprintf("%.1f", $e->{flowAvg}));
        readingsBulkUpdate($hash, "flow_min_24h", sprintf("%.1f", $e->{flowMin}));
        readingsBulkUpdate($hash, "flow_max_24h", sprintf("%.1f", $e->{flowMax}));
    }
    readingsBulkUpdate($hash, "fine_current",   $cur // "?");
    readingsBulkUpdate($hash, "fine_target",    $target // "?");
    readingsBulkUpdate($hash, "decision",       $info);
    readingsBulkUpdate($hash, "state",          ($manual ? "Auswertung: " : "") . $info);
    readingsEndUpdate($hash, 1);

    if (defined($target) && defined($cur) && $target != $cur) {
        HeatManager_Do($hash, "set $heater $rd $target", "curve",
                       "Heizkurve $rd $cur -> $target ($e->{reason})");
        HeatManager_VerifyLater($hash, $heater, $rd, $target, 1)
            if (!HeatManager_Sim($name, "curve"));
    }
    return $info;
}

# ============================================================================
# Regel ofen
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_OvenState
#   Zustand aus Einsatz- und Kacheltemperatur: Einsatz > hmOvenBurn -> brennt,
#   Kacheln > hmOvenStore -> speichert, sonst aus. Die Kacheln geben noch
#   Stunden Wärme ab; die 2 K Hysterese verhindert Flattern an der Schwelle.
# ----------------------------------------------------------------------------
sub HeatManager_OvenState {
    my ($hash) = @_;
    my $name  = $hash->{NAME};
    my $ins   = HeatManager_SensorVal(HeatManager_A($name, "hmOvenSensor"));
    my $tile  = HeatManager_SensorVal(HeatManager_A($name, "hmOvenTileSensor"));
    my $old   = ReadingsVal($name, "oven_state", "aus");
    my $store = HeatManager_A($name, "hmOvenStore");
    my $st    = "aus";
    if (defined($ins) && $ins > HeatManager_A($name, "hmOvenBurn")) {
        $st = "brennt";
    } elsif (defined($tile) && ($tile > $store || ($old ne "aus" && $tile > $store - 2))) {
        $st = "speichert";
    }
    return ($st, $ins, $tile);
}

# ----------------------------------------------------------------------------
# HeatManager_Oven
#   Heizt der Ofen, gehen die Thermostate in hmOvenRooms auf hmOvenTemp. Der
#   vorherige Zustand (auto oder Wert) liegt im Reading oven_prev_<thermostat>
#   und übersteht damit Neustarts. Beim Erkalten wird er wiederhergestellt -
#   aber nur, wenn noch unser Wert eingestellt ist; hat jemand inzwischen
#   selbst etwas eingestellt, bleibt das stehen.
#   Thermostate, die aus sind oder ohnehin niedriger stehen, bleiben unberührt.
# ----------------------------------------------------------------------------
sub HeatManager_Oven {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my ($st, $ins, $tile) = HeatManager_OvenState($hash);
    my $old  = ReadingsVal($name, "oven_state", "aus");
    my $otmp = HeatManager_A($name, "hmOvenTemp");
    my $sim  = HeatManager_Sim($name, "ofen");

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "oven_state",  $st);
    readingsBulkUpdate($hash, "oven_insert", $ins  // "?");
    readingsBulkUpdate($hash, "oven_tiles",  $tile // "?");
    readingsEndUpdate($hash, 1);

    foreach my $t (split(/[\s,]+/, HeatManager_A($name, "hmOvenRooms"))) {
        next if (!$t || !defined($defs{$t}));
        my $prevRd = "oven_prev_$t";
        my $prev   = ReadingsVal($name, $prevRd, "");
        my $des    = ReadingsVal($t, "desiredTemperature", "off");
        if ($st ne "aus") {
            next if ($prev ne "");                               # schon abgesenkt
            next if ($des !~ /^[\d.]+$/ || $des <= $otmp);       # aus/niedriger: nichts tun
            my $mode = ReadingsVal($t, "mode", "manual") eq "auto" ? "auto" : $des;
            readingsSingleUpdate($hash, $prevRd, $mode, 0);
            HeatManager_Do($hash, "set $t desiredTemperature $otmp", "ofen",
                           "Ofen $st: $t auf $otmp (vorher $mode)");
        } elsif ($prev ne "") {
            # nur zurücksetzen, wenn der Wert noch unserer ist
            if ($sim || ($des =~ /^[\d.]+$/ && $des == $otmp)) {
                HeatManager_Do($hash, "set $t desiredTemperature $prev", "ofen",
                               "Ofen aus: $t zurück auf $prev");
            }
            readingsDelete($hash, $prevRd);
        }
    }
    if ($st ne $old) {
        readingsSingleUpdate($hash, "oven_since", FmtDateTime(time()), 1);
        Log3($name, 3, "HeatManager $name: Ofen $old -> $st");
    }
    return $st;
}

# ============================================================================
# Regel klima
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_InWindow
#   Liegt die aktuelle Uhrzeit in einem der Fenster "HH:MM-HH:MM[,...]"?
# ----------------------------------------------------------------------------
sub HeatManager_InWindow {
    my ($win) = @_;
    my @lt  = localtime(time());
    my $now = sprintf("%02d:%02d", $lt[2], $lt[1]);
    foreach my $w (split(/[\s,]+/, $win // "")) {
        my ($a, $b) = split(/-/, $w);
        next if (!$a || !$b);
        return 1 if ($now ge $a && $now lt $b);
    }
    return 0;
}

# ----------------------------------------------------------------------------
# HeatManager_PowerOutage
#   Stromausfall = kein Netz am Wechselrichter. Erkannt wie in der vorhandenen
#   Solarsteuerung: Netzspannung unter hmOutageGridMin ODER Solarindex
#   (hmOutageIndexReading, d_solar:index) bei hmOutageIndexBelow oder darunter -
#   dann schaltet n_d_solar_index alle großen Verbraucher ab. Das Modul startet
#   die Klima dann nie und beendet einen eigenen Lauf sofort. Fehlende Werte
#   gelten nicht als Stromausfall.
# ----------------------------------------------------------------------------
sub HeatManager_PowerOutage {
    my ($name) = @_;
    my $v = HeatManager_SensorVal(HeatManager_A($name, "hmOutageGridSensor"));
    return 1 if (defined($v) && $v < HeatManager_A($name, "hmOutageGridMin"));
    my $i = HeatManager_SensorVal(HeatManager_A($name, "hmOutageIndexReading"));
    return 1 if (defined($i) && $i <= HeatManager_A($name, "hmOutageIndexBelow"));
    return 0;
}

# ----------------------------------------------------------------------------
# HeatManager_ClimaEnergyOk
#   Darf die Klima Strom verbrauchen? Akku über hmClimaSoc - beim Weiterlaufen
#   mit $margin Puffer, damit sie nicht an der Schwelle flattert - oder, falls
#   hmClimaGrid 1, Netzstrom ab hmClimaMinOutdoor Außentemperatur (Effizienz).
# ----------------------------------------------------------------------------
sub HeatManager_ClimaEnergyOk {
    my ($name, $margin) = @_;
    my $soc = HeatManager_SensorVal(HeatManager_A($name, "hmClimaSocReading"));
    return (1, "Akku $soc %")
        if (defined($soc) && $soc >= HeatManager_A($name, "hmClimaSoc") - ($margin // 0));
    if (HeatManager_A($name, "hmClimaGrid")) {
        my $out = HeatManager_SensorVal(HeatManager_A($name, "hmOutdoorSensor"));
        return (1, "Netzstrom, aussen $out C")
            if (defined($out) && $out >= HeatManager_A($name, "hmClimaMinOutdoor"));
    }
    return (0, "Akku " . ($soc // "?") . " %");
}

# ----------------------------------------------------------------------------
# HeatManager_Clima
#   Bei jeder Messung aufgerufen. clima_state "an" heißt: das Modul hat die
#   Klima gestartet - nur dann schaltet es sie auch wieder aus. Gesteuert wird
#   über autoTemperature des Automatik-Dummys; damit greifen dessen Logik und
#   die Klima-Heizgrenze weiter. Das Modul hält sich raus, wenn der Dummy
#   nicht auf auto steht (Nutzer hat übernommen) oder die vorhandene
#   Solar-Automatik läuft (Reading auto_on = on, gesetzt von n_d_solar_index).
# ----------------------------------------------------------------------------
sub HeatManager_Clima {
    my ($hash, $valveNow) = @_;
    my $name  = $hash->{NAME};
    my $room  = HeatManager_A($name, "hmClimaRoom");
    my $dummy = HeatManager_A($name, "hmClimaDevice");
    my $ac    = HeatManager_A($name, "hmClimaAc");
    my $now   = time();
    return undef if (!$room || !defined($defs{$dummy}));

    # gleitendes Ventilmittel des Raums über hmClimaValveMinutes
    my $win = HeatManager_A($name, "hmClimaValveMinutes") * 60;
    push @{$hash->{helper}{climaValve}}, [$now, $valveNow] if (defined($valveNow));
    @{$hash->{helper}{climaValve}} = grep { $now - $_->[0] <= $win } @{$hash->{helper}{climaValve} // []};
    my @v  = map { $_->[1] } @{$hash->{helper}{climaValve}};
    my $vs = 0; $vs += $_ for @v;
    my $avg = @v ? $vs / @v : 0;
    # erst werten, wenn der Zeitraum (bis auf ein Intervall) gefüllt ist
    my $siv  = HeatManager_A($name, "hmSampleInterval");
    my $full = (@v && ($now - $hash->{helper}{climaValve}[0][0]) >= $win - $siv) ? 1 : 0;

    # Startzähler täglich zurücksetzen
    my @lt  = localtime(time());
    my $day = sprintf("%04d-%02d-%02d", $lt[5] + 1900, $lt[4] + 1, $lt[3]);
    if (ReadingsVal($name, "clima_day", "") ne $day) {
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "clima_day", $day);
        readingsBulkUpdate($hash, "clima_starts_today", 0);
        readingsEndUpdate($hash, 0);
    }

    my $state   = ReadingsVal($name, "clima_state", "aus");
    my $since   = ReadingsVal($name, "clima_since", 0);
    my $inWin   = HeatManager_InWindow(HeatManager_A($name, "hmClimaTimes"));
    my $frei    = ReadingsVal(HeatManager_A($name, "hmClimaGate"), "freigabe", "on") eq "on";
    my $auto    = ReadingsVal($dummy, "mode", "") eq "auto";
    my $solar   = ReadingsVal($dummy, "auto_on", "off") eq "on";
    my $acOn    = ReadingsVal($ac, "power", "Off") eq "On";
    my ($eok, $etxt) = HeatManager_ClimaEnergyOk($name, $state eq "an" ? 10 : 0);
    my $smap    = HeatManager_SensorMap($name);
    my $rtemp   = $smap->{$room} ? HeatManager_SensorVal("$smap->{$room}[0]:$smap->{$room}[1]") : undef;
    my $target  = HeatManager_RoomTarget($room);
    my $outage = HeatManager_PowerOutage($name);
    my $present = HeatManager_Present($name);

    readingsSingleUpdate($hash, "clima_valve_avg", sprintf("%.0f", $avg), 0);
    readingsSingleUpdate($hash, "powerOutage", $outage ? "on" : "off", 1)
        if (ReadingsVal($name, "powerOutage", "") ne ($outage ? "on" : "off"));

    # --- läuft (von uns gestartet): abschalten? ---
    if ($state eq "an") {
        # Nutzer oder Solar-Automatik haben übernommen -> nur loslassen, nichts schalten
        my $other = !$auto ? "Nutzer (mode " . ReadingsVal($dummy, "mode", "") . ")"
                  : $solar ? "Solar-Automatik (auto_on)" : "";
        if ($other) {
            readingsBeginUpdate($hash);
            readingsBulkUpdate($hash, "clima_state", "aus");
            readingsBulkUpdate($hash, "clima_info",  "übernommen von $other");
            readingsEndUpdate($hash, 1);
            return undef;
        }
        # Stromausfall, Zeitfenster und Sperre sofort; Energie und erreichte
        # Raumtemperatur erst nach der Mindestlaufzeit
        my $run    = $now - $since;
        my $minRun = $run >= HeatManager_A($name, "hmClimaMinRun") * 60;
        my $why = $outage                                        ? "Stromausfall (kein Netz)"
                : !$inWin                                        ? "Zeitfenster vorbei"
                : !$frei                                         ? "Heizgrenze gesperrt"
                : !$present                                      ? "niemand zu Hause"
                : ($minRun && !$eok)                             ? "Energie: $etxt"
                : ($minRun && $avg < HeatManager_A($name, "hmClimaStopValve"))
                                                                 ? sprintf("Ventil %.0f %%", $avg)
                : ($minRun && defined($rtemp) && $rtemp >= $target + 0.5)
                                                                 ? sprintf("Raum %.1f C erreicht", $rtemp)
                :                                                  "";
        if ($why) {
            readingsBeginUpdate($hash);
            readingsBulkUpdate($hash, "clima_state", "aus");
            readingsBulkUpdate($hash, "clima_since", $now);
            readingsBulkUpdate($hash, "clima_info",  "aus: $why");
            readingsEndUpdate($hash, 1);
            HeatManager_Do($hash, "set $dummy autoTemperature aus", "klima", "Klima aus ($why)");
        }
        return undef;
    }

    # --- aus: starten? Alle Hinderungsgründe sammeln (Reading clima_info) ---
    my @no;
    push @no, "Stromausfall (kein Netz)"   if ($outage);
    push @no, sprintf("Ventil %.0f %%", $avg)
                                      if (!$full || $avg < HeatManager_A($name, "hmClimaValve"));
    push @no, "Zeitfenster"           if (!$inWin);
    push @no, "Heizgrenze"            if (!$frei);
    push @no, "niemand zu Hause"      if (!$present);
    # Aufheizphase nach einem Sollwertsprung: Ventil steht nur vorübergehend weit offen
    push @no, "Aufheizphase"          if (($now - ($hash->{helper}{desiredChange}{$room} // 0)) < HeatManager_A($name, "hmRampIgnore") * 60);
    # Profil senkt innerhalb der Mindestlaufzeit ab -> Start lohnt nicht
    my ($pc, $pn, $pl) = HeatManager_ProfileNow($room);
    push @no, "Profil senkt bald ab"  if ($pn && defined($pl) && $pl <= HeatManager_A($name, "hmClimaMinRun") && $pn->[2] < $pc->[2]);
    push @no, "Klima nicht auf auto"  if (!$auto);
    push @no, "Solar-Automatik aktiv" if ($solar);
    push @no, "Klima laeuft schon"    if ($acOn);
    push @no, $etxt                   if (!$eok);
    push @no, "max. Starts"           if (ReadingsVal($name, "clima_starts_today", 0) >= HeatManager_A($name, "hmClimaMaxStarts"));
    push @no, "Pause"                 if ($now - $since < HeatManager_A($name, "hmClimaMinOff") * 60);
    if (@no) {
        readingsSingleUpdate($hash, "clima_info", "kein Start: " . join(", ", @no), 0);
        return undef;
    }
    my $tset = HeatManager_A($name, "hmClimaSetTemp");
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "clima_state", "an");
    readingsBulkUpdate($hash, "clima_since", $now);
    readingsBulkUpdate($hash, "clima_starts_today", ReadingsVal($name, "clima_starts_today", 0) + 1);
    readingsBulkUpdate($hash, "clima_info", sprintf("an: %s Ventil %.0f %%, %s", $room, $avg, $etxt));
    readingsEndUpdate($hash, 1);
    HeatManager_Do($hash, "set $dummy autoTemperature $tset", "klima",
                   sprintf("Klima an (%s Ventil %.0f %%, %s)", $room, $avg, $etxt));
    return undef;
}


# ============================================================================
# Regel sonne
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_SunPlan
#   Morgens (hmSunCheckTime): ist für das Sonnenfenster (hmSunWindow) viel PV
#   angesagt (Summe der stündlichen PV-Prognose aus hmSunForecast) und mittags
#   nicht zu kalt (hmSunTempReading, DWD-Prognose 12 Uhr), wird die Heizkurve
#   für dieses Fenster um hmSunStep abgesenkt. Sonne durch die Fenster heizt
#   dann mit, Gas soll nicht gleichzeitig nachlegen. Am Fensterende wird der
#   Ausgangswert (sun_base) wiederhergestellt.
#   Die Prognose zählt Stunden als Today_Hour<HH>_PVforecast; Hour10 ist die
#   Stunde 09:00-10:00.
# ----------------------------------------------------------------------------
sub HeatManager_SunPlan {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my ($from, $to) = split(/-/, HeatManager_A($name, "hmSunWindow"));
    my ($fh) = split(/:/, $from);
    my ($th) = split(/:/, $to);
    my $fc   = HeatManager_A($name, "hmSunForecast");
    my $pv   = 0;
    my $have = 0;
    for my $hh ($fh + 1 .. $th) {
        my $v = HeatManager_SensorVal(sprintf("%s:Today_Hour%02d_PVforecast", $fc, $hh));
        next if (!defined($v));
        $pv += $v; $have++;
    }
    my $temp = HeatManager_SensorVal(HeatManager_A($name, "hmSunTempReading"));
    my $minPV = HeatManager_A($name, "hmSunPV");
    my $ok = $have && $pv >= $minPV
          && (!defined($temp) || $temp >= HeatManager_A($name, "hmSunMinTemp"));
    my $info = sprintf("PV %s-%s %.1f kWh (Schwelle %.1f), Mittag %s C",
                       $from, $to, $pv / 1000, $minPV / 1000, $temp // "?");
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "sun_forecast", $info);
    readingsBulkUpdate($hash, "sun_planned",  $ok ? "ja" : "nein");
    readingsEndUpdate($hash, 1);
    return $ok;
}

# ----------------------------------------------------------------------------
# HeatManager_SunTick
#   Bei jeder Messung: im Sonnenfenster und bei geplanter Sonne absenken,
#   außerhalb (oder wenn der Plan entfällt) den Ausgangswert zurückgeben.
#   Der Morgenplan wird einmal pro Tag ab hmSunCheckTime erstellt.
# ----------------------------------------------------------------------------
sub HeatManager_SunTick {
    my ($hash) = @_;
    my $name   = $hash->{NAME};
    my $heater = HeatManager_A($name, "hmHeater");
    my $rd     = HeatManager_A($name, "hmFineReading");
    my @lt     = localtime(time());
    my $day    = sprintf("%04d-%02d-%02d", $lt[5] + 1900, $lt[4] + 1, $lt[3]);
    my $hm     = sprintf("%02d:%02d", $lt[2], $lt[1]);

    if (ReadingsVal($name, "sun_day", "") ne $day && $hm ge HeatManager_A($name, "hmSunCheckTime")) {
        readingsSingleUpdate($hash, "sun_day", $day, 0);
        HeatManager_SunPlan($hash);
    }
    my $active  = ReadingsVal($name, "sun_active", "off") eq "on";
    my $want    = ReadingsVal($name, "sun_day", "") eq $day
               && ReadingsVal($name, "sun_planned", "nein") eq "ja"
               && HeatManager_InWindow(HeatManager_A($name, "hmSunWindow"));
    my $cur     = ReadingsVal($heater, $rd, undef);
    return undef if (!defined($cur) || $cur !~ /^-?\d+$/);

    if ($want && !$active) {
        my $t = $cur - HeatManager_A($name, "hmSunStep");
        my $mn = HeatManager_A($name, "hmFineMin");
        $t = $mn if ($t < $mn);
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "sun_active", "on");
        readingsBulkUpdate($hash, "sun_base",   $cur);
        readingsEndUpdate($hash, 1);
        return undef if ($t == $cur);
        HeatManager_Do($hash, "set $heater $rd $t", "sonne", "Sonne erwartet: $rd $cur -> $t");
        HeatManager_VerifyLater($hash, $heater, $rd, $t, 1) if (!HeatManager_Sim($name, "sonne"));
    } elsif (!$want && $active) {
        my $base = ReadingsVal($name, "sun_base", $cur);
        readingsSingleUpdate($hash, "sun_active", "off", 1);
        return undef if ($base == $cur && !HeatManager_Sim($name, "sonne"));
        HeatManager_Do($hash, "set $heater $rd $base", "sonne", "Sonnenfenster vorbei: $rd zurueck auf $base");
        HeatManager_VerifyLater($hash, $heater, $rd, $base, 1) if (!HeatManager_Sim($name, "sonne"));
    }
    return undef;
}

# ============================================================================
# Regel saison
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_Season
#   Einmal täglich (bei der Tagesauswertung): Heizbeginn, wenn das Mittel aus
#   Höchst- und Tiefstwert der Prognose (hmSeasonForecast, DWD fc0/fc1) an
#   hmSeasonDays Tagen in Folge unter hmSeasonOn liegt -> alle Thermostate auf
#   auto (Wochenplan greift). Heizende, wenn es hmSeasonDays Tage in Folge über
#   hmSeasonOff liegt -> alle Thermostate auf off (manual), wie der Autor es im
#   Sommer von Hand macht (spart Batterie der Thermostate).
#   Ausgangszustand: Mehrheit der Thermostate auf auto = Heizsaison.
# ----------------------------------------------------------------------------
sub HeatManager_Season {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my @th   = devspec2array(HeatManager_A($name, "hmThermostats"));
    return undef if (!@th);
    my $auto = grep { ReadingsVal($_, "mode", "") eq "auto" } @th;
    my $cur  = ReadingsVal($name, "season", $auto * 2 >= @th ? "heizen" : "sommer");

    # Tagesmittel der Prognose für heute und morgen
    my $dev = HeatManager_A($name, "hmSeasonForecast");
    my @m;
    for my $d (0, 1) {
        my $tx = HeatManager_SensorVal("$dev:fc${d}_Tx");
        my $tn = HeatManager_SensorVal("$dev:fc${d}_Tn");
        push @m, ($tx + $tn) / 2 if (defined($tx) && defined($tn));
    }
    return undef if (!@m);
    my $mean = $m[0];
    my ($on, $off) = (HeatManager_A($name, "hmSeasonOn"), HeatManager_A($name, "hmSeasonOff"));
    my $cnt = ReadingsVal($name, "season_count", 0);

    if ($cur eq "sommer") {
        $cnt = ($mean < $on) ? $cnt + 1 : 0;
    } else {
        $cnt = ($mean > $off) ? $cnt + 1 : 0;
    }
    my $info = sprintf("%s, Prognose-Mittel %.1f C, %d/%d Tage", $cur, $mean, $cnt, HeatManager_A($name, "hmSeasonDays"));
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "season",       $cur);
    readingsBulkUpdate($hash, "season_count", $cnt);
    readingsBulkUpdate($hash, "season_info",  $info);
    readingsEndUpdate($hash, 1);
    return undef if ($cnt < HeatManager_A($name, "hmSeasonDays"));

    my $new = $cur eq "sommer" ? "heizen" : "sommer";
    my $val = $new eq "heizen" ? "auto" : "off";
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "season",       $new);
    readingsBulkUpdate($hash, "season_count", 0);
    readingsBulkUpdate($hash, "season_info",  "Wechsel nach $new (Prognose-Mittel " . sprintf("%.1f", $mean) . " C)");
    readingsEndUpdate($hash, 1);
    # nacheinander mit Abstand, damit der MAX-Funkstick nicht überlastet
    my $i = 0;
    foreach my $t (@th) {
        my $cmd = "set $t desiredTemperature $val";
        if ($i == 0) {
            HeatManager_Do($hash, $cmd, "saison", "Heizsaison: $new (Thermostate $val)");
        } else {
            my $delay = 20 * $i;
            if (HeatManager_Sim($name, "saison")) {
                HeatManager_Do($hash, $cmd, "saison");
            } else {
                InternalTimer(gettimeofday() + $delay, sub { HeatManager_Safe($hash, "Saison", sub { HeatManager_Do($hash, $cmd, "saison") }) }, "season:$name:$t", 0);
            }
        }
        $i++;
    }
    return undef;
}

# ============================================================================
# Schalten, Prüfen, Melden
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_Do
#   Einziger Weg, auf dem das Modul schaltet. Simuliert die Regel
#   (HeatManager_Sim): nur Reading sim_<regel> und Log. Sonst Befehl
#   ausführen und optional melden.
# ----------------------------------------------------------------------------
sub HeatManager_Do {
    my ($hash, $cmd, $rule, $msg) = @_;
    my $name = $hash->{NAME};
    if (HeatManager_Sim($name, $rule)) {
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "sim_$rule",   $cmd);
        readingsBulkUpdate($hash, "last_action", "SIMULATION: $cmd");
        readingsEndUpdate($hash, 1);
        Log3($name, 3, "HeatManager $name: SIMULATION $cmd");
        return undef;
    }
    my $ret = AnalyzeCommandChain(undef, $cmd);
    Log3($name, 3, "HeatManager $name: $cmd" . ($ret ? " -> $ret" : ""));
    readingsSingleUpdate($hash, "last_action", $cmd . ($ret ? " -> $ret" : ""), 1);
    HeatManager_Notify($hash, $msg) if ($msg);
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_VerifyLater
#   SolvisClient setzt Werte über die Bedienoberfläche des Reglers (OCR und
#   Klicks); benutzt jemand die Fernbedienung (HumanAccess), wartet der Server.
#   Deshalb nach 3 min prüfen und bis zu dreimal wiederholen, danach melden.
# ----------------------------------------------------------------------------
sub HeatManager_VerifyLater {
    my ($hash, $heater, $rd, $target, $try) = @_;
    my $name = $hash->{NAME};
    RemoveInternalTimer("verify:$name");
    InternalTimer(gettimeofday() + 180, sub { HeatManager_Safe($hash, "Pruefung", sub {
        my $v = ReadingsVal($heater, $rd, "");
        if ($v eq $target) {
            readingsSingleUpdate($hash, "verify", "ok ($rd=$target)", 1);
            return;
        }
        if ($try >= 4) {
            readingsSingleUpdate($hash, "verify", "FEHLER: $rd ist $v statt $target", 1);
            HeatManager_Notify($hash, "HeatManager: $rd ist $v statt $target");
            return;
        }
        readingsSingleUpdate($hash, "verify", "Versuch $try: $rd=$v, wiederhole", 1);
        AnalyzeCommandChain(undef, "set $heater $rd $target")
            if (ReadingsVal($heater, "HumanAccess", "none") eq "none");
        HeatManager_VerifyLater($hash, $heater, $rd, $target, $try + 1);
    }) }, "verify:$name", 0);
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Notify
#   Meldung über hmNotifyCmd (z. B. {send_to_one("michael","N","Heizung","$MSG")}).
# ----------------------------------------------------------------------------
sub HeatManager_Notify {
    my ($hash, $msg) = @_;
    my $cmd = HeatManager_A($hash->{NAME}, "hmNotifyCmd");
    return undef if (!$cmd);
    $cmd =~ s/\$MSG/$msg/g;
    AnalyzeCommandChain(undef, $cmd);
    return undef;
}

# ============================================================================
# set / get
# ============================================================================

# ----------------------------------------------------------------------------
# HeatManager_Set
#   evaluate      - Heizkurven-Auswertung jetzt (in der Simulation ohne Wirkung)
#   clearSamples  - gesammelte Messwerte verwerfen
# ----------------------------------------------------------------------------
sub HeatManager_Set {
    my ($hash, $name, $cmd, @args) = @_;
    return "Unknown argument $cmd, choose one of evaluate:noArg clearSamples:noArg"
        if (!defined($cmd) || $cmd !~ /^(evaluate|clearSamples)$/);
    return HeatManager_Curve($hash, 1) if ($cmd eq "evaluate");
    $hash->{helper}{samples} = [];
    readingsDelete($hash, ".samples");
    readingsSingleUpdate($hash, "state", "Messwerte geloescht", 1);
    return undef;
}

# ----------------------------------------------------------------------------
# HeatManager_Get
#   status - Auswertung und Zustände als Text, ohne etwas zu schalten.
# ----------------------------------------------------------------------------
sub HeatManager_Get {
    my ($hash, $name, $cmd) = @_;
    return "Unknown argument $cmd, choose one of status:noArg"
        if (!defined($cmd) || $cmd ne "status");
    my $e = HeatManager_Evaluate($hash);
    return join("\n",
        "HeatManager v$HM_VERSION" . (!HeatManager_A($name, "hmSimulate") ? ""
            : " (Simulation" . (HeatManager_A($name, "hmLive") ne "" ? ", scharf: " . HeatManager_A($name, "hmLive") : "") . ")"),
        "Messwerte 24h:    $e->{samples} ($e->{samplePct} %)",
        sprintf("Ventile Mittel:   %.1f %%", $e->{valveAvg}),
        "Hoechstes Ventil: " . ($e->{maxRoom} ? sprintf("%s %.0f %%", $e->{maxRoom}, $e->{maxValve}) : "-"),
        "Zu kalt:          " . ($e->{coldRoom} ? "$e->{coldRoom} $e->{coldMin} min" : "-"),
        "Vorlauf:          " . (defined(HeatManager_FlowVal($name)) ? sprintf("jetzt %.1f °C", HeatManager_FlowVal($name)) : "jetzt -")
            . (defined($e->{flowAvg}) ? sprintf(", 24h Ø %.1f °C (%.1f-%.1f)", $e->{flowAvg}, $e->{flowMin}, $e->{flowMax}) : ""),
        "Entscheidung:     " . ($e->{step} > 0 ? "+1" : $e->{step} < 0 ? "-1" : "0") . " - $e->{reason}",
        "Ofen:             " . ReadingsVal($name, "oven_state", "?")
            . " (Einsatz " . ReadingsVal($name, "oven_insert", "?")
            . ", Kacheln " . ReadingsVal($name, "oven_tiles", "?") . ")",
        "Klima:            " . ReadingsVal($name, "clima_state", "aus") . " - " . ReadingsVal($name, "clima_info", "-"),
        "powerOutage:      " . ReadingsVal($name, "powerOutage", "off"),
        "Sonne:            " . ReadingsVal($name, "sun_planned", "-") . " - " . ReadingsVal($name, "sun_forecast", "-")
            . (ReadingsVal($name, "sun_active", "off") eq "on" ? " (aktiv)" : ""),
        "Saison:           " . ReadingsVal($name, "season_info", "-"),
        "Rampe:            " . ReadingsVal($name, "rampe_info", "-"),
        "Tagsueber:        " . ReadingsVal($name, "day_info", "-")
            . (HeatManager_Sim($name, "tag") ? " (Simulation)" : ""),
        "Ausgenommen:      " . ReadingsVal($name, "excluded_rooms", "none"));
}

1;

=pod
=item device
=item summary    Heizungsoptimierung: Heizkurve, Standby, Klima, Kachelofen, Sonne, Saison, Rampe, Nachregelung, Frostschutz
=item summary_DE Heizungsoptimierung: Heizkurve, Standby, Klima, Kachelofen, Sonne, Saison, Rampe, Nachregelung, Frostschutz
=begin html

<a id="HeatManager"></a>
<h3>HeatManager</h3>
<ul>
  <p>Optimiert eine Gasheizung mit Heizkörperthermostaten: weniger Gas, ohne Komfort zu verlieren.
  Das Modul misst alle <code>hmSampleInterval</code> Sekunden die Ventile der Thermostate und
  schaltet ausschließlich über Fremdgeräte (Wärmeerzeuger, Thermostate, Klima).</p>

  <h4>Die Regeln auf einen Blick</h4>
  <table>
    <tr><th align="left">Regel</th><th align="left">Was sie macht</th></tr>
    <tr><td><b>curve</b></td><td>Täglich um <code>hmCheckTime</code>: Heizkurve (Feineinstellung des Wärmeerzeugers) um eine Stufe anpassen. Ventile im Mittel fast zu &rarr; runter; ein Raum zu kalt oder ein Ventil dauerhaft weit offen &rarr; rauf.</td></tr>
    <tr><td><b>standby</b></td><td>Heizkreis in Standby, wenn alle Ventile praktisch zu sind; zurück, wenn wieder Wärme gebraucht wird (Hysterese, Mindestzeit).</td></tr>
    <tr><td><b>klima</b></td><td>Steht das Ventil des Klima-Raums lange weit offen, heizt das Klimagerät mit, statt dass die Kurve für alle steigt. Nur im Zeitfenster, mit Akku/Freigabe, begrenzten Starts, wenn jemand zu Hause ist.</td></tr>
    <tr><td><b>ofen</b></td><td>Brennt der Kachelofen oder speichern die Kacheln noch, werden die mitbeheizten Räume abgesenkt und danach wiederhergestellt.</td></tr>
    <tr><td><b>sonne</b></td><td>Viel PV angesagt (Sonne durch die Fenster): Kurve im Sonnenfenster eine Stufe tiefer, danach zurück.</td></tr>
    <tr><td><b>saison</b></td><td>Heizbeginn/-ende nach Wetterprognose: Thermostate auf <code>auto</code> bzw. <code>off</code>.</td></tr>
    <tr><td><b>rampe</b></td><td>Vor einem Sprung nach oben im Wochenprofil wird der Zwischenwert gesetzt, damit nicht alle Ventile gleichzeitig aufreißen.</td></tr>
    <tr><td><b>tag</b></td><td>Nachregelung tagsüber: stündlich, wenn die Wohnräume lange weit offene Ventile haben und zu kalt sind, Feineinstellung +1 (höchstens <code>hmDayMaxSteps</code> pro Tag, nur nach oben).</td></tr>
    <tr><td><b>frost</b></td><td>Grundtemperatur für einen Heizkreis in Standby (z. B. leere Wohnung): Raum unter <code>hmFrostOn</code> &rarr; Heizkreis auf <code>hmFrostModeHeat</code>, ab <code>hmFrostOff</code> zurück auf <code>hmFrostModeIdle</code>. Ohne <code>hmFrostSensor</code> aus; schaltet nur, wenn <code>frost</code> in <code>hmLive</code> steht.</td></tr>
  </table>
  <br>

  <a id="HeatManager-define"></a>
  <h4>Define</h4>
  <p><code>define &lt;name&gt; HeatManager</code> &ndash; alle Ein- und Ausgänge werden über Attribute zugeordnet.</p>

  <a id="HeatManager-set"></a>
  <h4>Set</h4>
  <ul>
    <li><a id="HeatManager-set-evaluate"></a><b>evaluate</b> &ndash; Heizkurven-Auswertung der letzten 24 h jetzt ausführen (simuliert, wenn curve simuliert)</li>
    <li><a id="HeatManager-set-clearSamples"></a><b>clearSamples</b> &ndash; gesammelte Messwerte verwerfen</li>
  </ul>

  <a id="HeatManager-get"></a>
  <h4>Get</h4>
  <ul>
    <li><a id="HeatManager-get-status"></a><b>status</b> &ndash; Auswertung und Zustände aller Regeln als Text</li>
  </ul>
  <br>

  <a id="HeatManager-attr"></a>
  <h3>Attribute</h3>
  <p>Listen von Geräten werden mit Komma (oder Leerzeichen) getrennt.</p>
  <a id="HeatManager-attr-allgemein"></a>
  <h4>Allgemein: Simulation und Regeln</h4>
  <p>Standard ist die <b>Simulation</b>: das Modul rechnet und schreibt in <code>sim_&lt;regel&gt;</code> und <code>last_action</code>, was es tun würde, schaltet aber nichts.</p>
    <ul>
      <li><a id="HeatManager-attr-hmSimulate"></a><b>hmSimulate</b><br>
          1 = alle Regeln nur simulieren, 0 = alle scharf (außer <code>hmSimOnly</code>) (Default <code>1</code>).</li>
      <li><a id="HeatManager-attr-hmRules"></a><b>hmRules</b><br>
          aktive Regeln (die anderen laufen gar nicht) (Default <code>curve,standby,klima,ofen,sonne,saison,rampe,tag,frost</code>).</li>
      <li><a id="HeatManager-attr-hmLive"></a><b>hmLive</b><br>
          Regeln, die trotz <code>hmSimulate 1</code> bzw. <code>hmSimOnly</code> echt schalten. <code>frost</code> schaltet <b>nur</b>, wenn es hier steht.</li>
      <li><a id="HeatManager-attr-hmSimOnly"></a><b>hmSimOnly</b><br>
          Regeln, die auch bei <code>hmSimulate 0</code> nur simulieren, bis sie in <code>hmLive</code> stehen (neue Regeln); <code>none</code> = keine (Default <code>tag</code>).</li>
      <li><a id="HeatManager-attr-hmSampleInterval"></a><b>hmSampleInterval</b><br>
          Messintervall in Sekunden (mindestens 60) (Default <code>300</code>).</li>
      <li><a id="HeatManager-attr-hmNotifyCmd"></a><b>hmNotifyCmd</b><br>
          FHEM-Befehl für Meldungen, <code>$MSG</code> wird ersetzt, z. B. <code>{send_to_one("michael","N","Heizung","$MSG")}</code></li>
      <li><a id="HeatManager-attr-disable"></a><b>disable</b><br>
          1 = Modul angehalten (Default <code>0</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-raeume"></a>
  <h4>Thermostate, Räume, Sensoren</h4>
  <p>Welche Thermostate das Modul sieht und womit es die Raumtemperatur misst.</p>
    <ul>
      <li><a id="HeatManager-attr-hmThermostats"></a><b>hmThermostats</b><br>
          devspec der Heizkörperthermostate, z. B. feste Liste <code>MAX_0404e5,MAX_040549</code> (Komma, da devspec) (Default <code>type=HeatingThermostat</code>).</li>
      <li><a id="HeatManager-attr-hmIgnore"></a><b>hmIgnore</b><br>
          Thermostate, die nie bewertet werden (z. B. Keller)</li>
      <li><a id="HeatManager-attr-hmRoomSensors"></a><b>hmRoomSensors</b><br>
          Thermostat:Raumsensor[:Reading], z. B. <code>MAX_040549:Mobil5data</code>. Nur diese Räume gelten in curve als &bdquo;zu kalt&ldquo; (der Thermostatfühler sitzt am Heizkörper)</li>
      <li><a id="HeatManager-attr-hmCurveRooms"></a><b>hmCurveRooms</b><br>
          nur diese Thermostate zählen für das Ventilmittel von curve und tag (leer = alle). Für Räume, die absichtlich kühl laufen und sonst das Mittel drücken</li>
      <li><a id="HeatManager-attr-hmOutdoorSensor"></a><b>hmOutdoorSensor</b><br>
          Außentemperatur (Gerät:Reading) (Default <code>Mobil3data:temperature</code>).</li>
      <li><a id="HeatManager-attr-hmFlowSensor"></a><b>hmFlowSensor</b><br>
          Vorlauftemperatur (Gerät:Reading, <code>none</code> = aus); nur Anzeige, Werte außerhalb 0&ndash;120 °C werden verworfen (Default <code>mySolvis:S12.Vorlauftemperatur_HK1</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-heater"></a>
  <h4>Wärmeerzeuger</h4>
  <p>Gestellt wird die Feineinstellung (Parallelverschiebung der Heizkurve), bei der SolvisMax über SolvisClient. Nach dem Setzen wird nach 3 min geprüft, ob der Wert am Regler angekommen ist (bis zu dreimal).</p>
    <ul>
      <li><a id="HeatManager-attr-hmHeater"></a><b>hmHeater</b><br>
          Gerät des Wärmeerzeugers (Default <code>mySolvis</code>).</li>
      <li><a id="HeatManager-attr-hmFineReading"></a><b>hmFineReading</b><br>
          Reading/Set-Befehl der Feineinstellung (Default <code>C15.TemperaturFeineinstellung_HK2</code>).</li>
      <li><a id="HeatManager-attr-hmModeReading"></a><b>hmModeReading</b><br>
          Reading/Set-Befehl der Betriebsart (für standby und tag) (Default <code>C12.Anlagenmodus_HK2</code>).</li>
      <li><a id="HeatManager-attr-hmFineMin"></a><b>hmFineMin</b><br>
          untere Grenze der Feineinstellung (Default <code>-3</code>).</li>
      <li><a id="HeatManager-attr-hmFineMax"></a><b>hmFineMax</b><br>
          obere Grenze der Feineinstellung (Default <code>2</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-curve"></a>
  <h4>Regel curve (Heizkurve, täglich)</h4>
  <p>Wertet die Messungen der letzten 24 h aus, höchstens eine Stufe pro Tag. Aufheizphasen nach einem Sollwertsprung und Räume, die Ofen oder Klima gerade mitheizen, werden nicht gewertet.</p>
    <ul>
      <li><a id="HeatManager-attr-hmCheckTime"></a><b>hmCheckTime</b><br>
          Uhrzeit der täglichen Auswertung (Default <code>05:00</code>).</li>
      <li><a id="HeatManager-attr-hmValveLow"></a><b>hmValveLow</b><br>
          Ventilmittel 24 h darunter (und kein Raum zu kalt) &rarr; &minus;1 (Default <code>10</code>).</li>
      <li><a id="HeatManager-attr-hmValveHigh"></a><b>hmValveHigh</b><br>
          ein Raum im Mittel darüber &rarr; +1 (Default <code>60</code>).</li>
      <li><a id="HeatManager-attr-hmColdDelta"></a><b>hmColdDelta</b><br>
          K unter Soll gilt als zu kalt (nur Räume mit hmRoomSensors) (Default <code>0.5</code>).</li>
      <li><a id="HeatManager-attr-hmColdMinutes"></a><b>hmColdMinutes</b><br>
          so viele Minuten zu kalt &rarr; +1 (Default <code>60</code>).</li>
      <li><a id="HeatManager-attr-hmWarmDelta"></a><b>hmWarmDelta</b><br>
          zeigt der Raumsensor eines Raums (hmRoomSensors) mindestens Soll + so viele K, zählt sein offenes Ventil in dieser Zeit
          nicht für <code>hmValveHigh</code> (Default <code>0</code>). Der Raum ist dann warm genug; das Ventil steht nur offen, weil der
          Fühler am Heizkörper kühler misst, z. B. Stunden nach dem Ofen. <code>99</code> = aus (Verhalten bis v0.12.0).
          <code>valve_max_room</code> zeigt das so bereinigte Mittel.</li>
      <li><a id="HeatManager-attr-hmColdValve"></a><b>hmColdValve</b><br>
          ein Raum zählt nur als zu kalt, solange sein Ventil mindestens so weit offen ist (Default <code>80</code> %).
          Ist das Ventil weiter zu, regelt das Thermostat selbst ab (z. B. weil sein Fühler am Heizkörper
          wärmer misst als der Raumsensor) &ndash; mehr Vorlauf hilft dann nicht. <code>0</code> = immer werten (Verhalten bis v0.11.0).</li>
      <li><a id="HeatManager-attr-hmRampIgnore"></a><b>hmRampIgnore</b><br>
          Minuten nach einem Sollwertsprung, die nicht gewertet werden (Default <code>90</code>).</li>
      <li><a id="HeatManager-attr-hmHandDelta"></a><b>hmHandDelta</b><br>
          liegt das Soll eines Thermostats mehr als so viele K über seinem Wochenprofil (oder steht es auf
          <code>boost</code>), wurde es von Hand hochgedreht: der Raum zählt dann nicht für
          curve und tag (weder Ventil noch &bdquo;zu kalt&ldquo;) und erscheint in
          <code>excluded_rooms</code> als <code>hand</code>. Thermostate ohne Profil werden nicht
          geprüft. <code>0</code> = aus (Default <code>0.5</code>).</li>
      <li><a id="HeatManager-attr-hmMinSamplesPct"></a><b>hmMinSamplesPct</b><br>
          Mindestanteil gemessener Zeit in %, sonst keine Entscheidung (Default <code>50</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-tag"></a>
  <h4>Regel tag (Nachregelung tagsüber)</h4>
  <p>Stündlich im Zeitfenster: Ventile in mindestens 80 % der Messungen der letzten <code>hmDayMinutes</code> über <code>hmDayValve</code> und mindestens <code>hmDayColdRooms</code> Räume <code>hmDayColdDelta</code> unter Soll (Raumsensor, sonst Thermostatfühler) &rarr; Feineinstellung +1. Nur nach oben; abgesenkt wird nur in curve. Nicht bei Aufheizphase, Ofen, Klima, Sonnenabsenkung, Bedienung am Regler (<code>HumanAccess</code>), Standby, Abwesenheit (<code>hmClimaPresence</code>).</p>
    <ul>
      <li><a id="HeatManager-attr-hmDayTimes"></a><b>hmDayTimes</b><br>
          Zeitfenster der stündlichen Prüfung (Default <code>07:00-21:00</code>).</li>
      <li><a id="HeatManager-attr-hmDayValve"></a><b>hmDayValve</b><br>
          Ventilmittel in % ... (Default <code>50</code>).</li>
      <li><a id="HeatManager-attr-hmDayMinutes"></a><b>hmDayMinutes</b><br>
          ... seit so vielen Minuten; zugleich Mindestabstand zwischen zwei Stufen (Default <code>120</code>).</li>
      <li><a id="HeatManager-attr-hmDayColdDelta"></a><b>hmDayColdDelta</b><br>
          K unter Soll gilt als zu kalt (Default <code>0.8</code>).</li>
      <li><a id="HeatManager-attr-hmDayColdRooms"></a><b>hmDayColdRooms</b><br>
          so viele Räume müssen zu kalt sein (Default <code>2</code>).</li>
      <li><a id="HeatManager-attr-hmDayMaxSteps"></a><b>hmDayMaxSteps</b><br>
          höchstens so viele Stufen pro Tag (Default <code>2</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-standby"></a>
  <h4>Regel standby</h4>
  <p>Getrennte Schwellen und eine Mindestverweildauer verhindern das Hin- und Herschalten.</p>
    <ul>
      <li><a id="HeatManager-attr-hmStandbyLow"></a><b>hmStandbyLow</b><br>
          Ventilmittel aller Thermostate in % darunter &rarr; Standby (Default <code>1.5</code>).</li>
      <li><a id="HeatManager-attr-hmStandbyHigh"></a><b>hmStandbyHigh</b><br>
          darüber &rarr; wieder Betrieb (Default <code>3</code>).</li>
      <li><a id="HeatManager-attr-hmStandbyMinTime"></a><b>hmStandbyMinTime</b><br>
          Minuten, die jeder Zustand mindestens bleibt (Default <code>30</code>).</li>
      <li><a id="HeatManager-attr-hmStandbyModeOn"></a><b>hmStandbyModeOn</b><br>
          Wert für hmModeReading: Standby (Default <code>Standby</code>).</li>
      <li><a id="HeatManager-attr-hmStandbyModeOff"></a><b>hmStandbyModeOff</b><br>
          Wert für hmModeReading: Betrieb (Default <code>Timer</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-klima"></a>
  <h4>Regel klima</h4>
  <p>Gesetzt wird <code>autoTemperature</code> am Automatik-Dummy; läuft dort die Solar-Automatik (<code>auto_on</code>) oder hat der Nutzer übernommen, hält sich das Modul raus. Kein Start in der Aufheizphase und wenn das Profil des Klima-Raums innerhalb der Mindestlaufzeit absenkt.</p>
    <ul>
      <li><a id="HeatManager-attr-hmClimaRoom"></a><b>hmClimaRoom</b><br>
          Thermostat, dessen Ventil auslöst (Default <code>MAX_040549</code>).</li>
      <li><a id="HeatManager-attr-hmClimaDevice"></a><b>hmClimaDevice</b><br>
          Automatik-Dummy der Klima (Default <code>d_clima_gaestezimmer</code>).</li>
      <li><a id="HeatManager-attr-hmClimaAc"></a><b>hmClimaAc</b><br>
          Klimagerät (Readings power, mode) (Default <code>net_ac_86E6</code>).</li>
      <li><a id="HeatManager-attr-hmClimaGate"></a><b>hmClimaGate</b><br>
          Gerät mit Reading <code>freigabe</code> (Klima-Heizgrenze) (Default <code>d_klima_heizgrenze</code>).</li>
      <li><a id="HeatManager-attr-hmClimaAffected"></a><b>hmClimaAffected</b><br>
          Räume, die die Klima mitheizt (werden dann in curve nicht gewertet) (Default <code>MAX_0404e5 MAX_040549</code>).</li>
      <li><a id="HeatManager-attr-hmClimaValve"></a><b>hmClimaValve</b><br>
          Ventilmittel in % für den Start ... (Default <code>50</code>).</li>
      <li><a id="HeatManager-attr-hmClimaValveMinutes"></a><b>hmClimaValveMinutes</b><br>
          ... gemittelt über so viele Minuten (Default <code>60</code>).</li>
      <li><a id="HeatManager-attr-hmClimaStopValve"></a><b>hmClimaStopValve</b><br>
          Ventilmittel in % darunter &rarr; aus (nach der Mindestlaufzeit) (Default <code>10</code>).</li>
      <li><a id="HeatManager-attr-hmClimaTimes"></a><b>hmClimaTimes</b><br>
          Zeitfenster (Default <code>07:00-20:30</code>).</li>
      <li><a id="HeatManager-attr-hmClimaSetTemp"></a><b>hmClimaSetTemp</b><br>
          Solltemperatur an der Klima (Default <code>26</code>).</li>
      <li><a id="HeatManager-attr-hmClimaSoc"></a><b>hmClimaSoc</b><br>
          Akku-Mindeststand in % (Default <code>60</code>).</li>
      <li><a id="HeatManager-attr-hmClimaSocReading"></a><b>hmClimaSocReading</b><br>
          Akkustand (Gerät:Reading) (Default <code>rem_MQTT2_SMART_SHUNT1:data_state_of_charge_shunt_state</code>).</li>
      <li><a id="HeatManager-attr-hmClimaGrid"></a><b>hmClimaGrid</b><br>
          1 = auch mit Netzstrom (Default <code>0</code>).</li>
      <li><a id="HeatManager-attr-hmClimaMinOutdoor"></a><b>hmClimaMinOutdoor</b><br>
          Netzstrom erst ab dieser Außentemperatur (Default <code>3</code>).</li>
      <li><a id="HeatManager-attr-hmClimaMinRun"></a><b>hmClimaMinRun</b><br>
          Mindestlaufzeit in Minuten (Default <code>60</code>).</li>
      <li><a id="HeatManager-attr-hmClimaMinOff"></a><b>hmClimaMinOff</b><br>
          Mindestpause in Minuten (Default <code>60</code>).</li>
      <li><a id="HeatManager-attr-hmClimaMaxStarts"></a><b>hmClimaMaxStarts</b><br>
          Starts pro Tag (Default <code>2</code>).</li>
      <li><a id="HeatManager-attr-hmClimaPresence"></a><b>hmClimaPresence</b><br>
          Gerät:Reading:Regex für &bdquo;jemand zu Hause&ldquo;; niemand da &rarr; kein Start bzw. aus; <code>none</code> = aus (Default <code>irgendwer:anwesend:on</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-outage"></a>
  <h4>Stromausfall</h4>
  <p>Kein Netz am Wechselrichter: die Klima startet nie, ein laufender Lauf endet sofort (Reading <code>powerOutage</code>).</p>
    <ul>
      <li><a id="HeatManager-attr-hmOutageGridSensor"></a><b>hmOutageGridSensor</b><br>
          Netzspannung (Gerät:Reading) (Default <code>MQTT2_Wechselrichter1:netzspannung</code>).</li>
      <li><a id="HeatManager-attr-hmOutageGridMin"></a><b>hmOutageGridMin</b><br>
          V darunter = Stromausfall (Default <code>100</code>).</li>
      <li><a id="HeatManager-attr-hmOutageIndexReading"></a><b>hmOutageIndexReading</b><br>
          Solarindex der vorhandenen Logik (Gerät:Reading) (Default <code>d_solar:index</code>).</li>
      <li><a id="HeatManager-attr-hmOutageIndexBelow"></a><b>hmOutageIndexBelow</b><br>
          Index kleiner/gleich = Stromausfall (Default <code>-40</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-ofen"></a>
  <h4>Regel ofen</h4>
  <p>Vorheriger Zustand (<code>auto</code> oder Wert) wird gemerkt und danach wiederhergestellt &ndash; nur, wenn noch der Ofenwert eingestellt ist (Nutzeränderungen bleiben).</p>
    <ul>
      <li><a id="HeatManager-attr-hmOvenSensor"></a><b>hmOvenSensor</b><br>
          Thermoelement am Stahleinsatz (Gerät:Reading) (Default <code>MQTT2_MAX6675_01:Temperatur</code>).</li>
      <li><a id="HeatManager-attr-hmOvenTileSensor"></a><b>hmOvenTileSensor</b><br>
          Sensor auf den Kacheln (Gerät:Reading) (Default <code>XMI_158d00045d0119:temperature</code>).</li>
      <li><a id="HeatManager-attr-hmOvenBurn"></a><b>hmOvenBurn</b><br>
          Einsatz in °C darüber &rarr; brennt (Default <code>60</code>).</li>
      <li><a id="HeatManager-attr-hmOvenStore"></a><b>hmOvenStore</b><br>
          Kacheln in °C darüber &rarr; speichert (2 K Hysterese) (Default <code>35</code>).</li>
      <li><a id="HeatManager-attr-hmOvenTemp"></a><b>hmOvenTemp</b><br>
          Soll der Ofenräume, solange er heizt (Default <code>17</code>).</li>
      <li><a id="HeatManager-attr-hmOvenRooms"></a><b>hmOvenRooms</b><br>
          mitbeheizte Räume (Thermostate) (Default <code>MAX_040549 MAX_0437c3 MAX_06e2ff</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-sonne"></a>
  <h4>Regel sonne</h4>
  <p>Tagesplan ab <code>hmSunCheckTime</code> aus der PV-Prognose; im Fenster eine Stufe tiefer, danach zurück auf den Ausgangswert.</p>
    <ul>
      <li><a id="HeatManager-attr-hmSunForecast"></a><b>hmSunForecast</b><br>
          SolarForecast-Gerät (Today_HourHH_PVforecast) (Default <code>Forecast</code>).</li>
      <li><a id="HeatManager-attr-hmSunWindow"></a><b>hmSunWindow</b><br>
          Sonnenfenster (Default <code>09:00-15:00</code>).</li>
      <li><a id="HeatManager-attr-hmSunCheckTime"></a><b>hmSunCheckTime</b><br>
          ab dann Tagesplan erstellen (Default <code>06:00</code>).</li>
      <li><a id="HeatManager-attr-hmSunPV"></a><b>hmSunPV</b><br>
          Wh PV im Fenster für &bdquo;sonnig&ldquo; (Default <code>8000</code>).</li>
      <li><a id="HeatManager-attr-hmSunTempReading"></a><b>hmSunTempReading</b><br>
          Temperaturprognose mittags (Gerät:Reading) (Default <code>rem_DWD:fc0_12_TTT</code>).</li>
      <li><a id="HeatManager-attr-hmSunMinTemp"></a><b>hmSunMinTemp</b><br>
          darunter keine Absenkung (Default <code>3</code>).</li>
      <li><a id="HeatManager-attr-hmSunStep"></a><b>hmSunStep</b><br>
          Stufen Absenkung (Default <code>1</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-saison"></a>
  <h4>Regel saison</h4>
  <p>Täglich mit der Auswertung; schaltet die Thermostate mit 20 s Abstand.</p>
    <ul>
      <li><a id="HeatManager-attr-hmSeasonForecast"></a><b>hmSeasonForecast</b><br>
          DWD-Gerät (fc0_Tx/Tn, fc1_Tx/Tn) (Default <code>rem_DWD</code>).</li>
      <li><a id="HeatManager-attr-hmSeasonOn"></a><b>hmSeasonOn</b><br>
          Prognose-Tagesmittel darunter &rarr; heizen (<code>auto</code>) (Default <code>12</code>).</li>
      <li><a id="HeatManager-attr-hmSeasonOff"></a><b>hmSeasonOff</b><br>
          darüber &rarr; Sommer (<code>off</code>) (Default <code>16</code>).</li>
      <li><a id="HeatManager-attr-hmSeasonDays"></a><b>hmSeasonDays</b><br>
          so viele Tage in Folge (Default <code>3</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-attr-rampe"></a>
  <h4>Regel rampe</h4>
  <p>Gesetzt wird <code>desiredTemperature auto &lt;Mittel&gt;</code> (ein Funkbefehl, das Thermostat bleibt im Automatikbetrieb). Nur Thermostate auf <code>auto</code>, deren Soll gerade dem Profil entspricht; mehrere Befehle im Abstand von 15 s.</p>
    <ul>
      <li><a id="HeatManager-attr-hmRampMinutes"></a><b>hmRampMinutes</b><br>
          so viele Minuten vor dem Profilsprung (Default <code>30</code>).</li>
      <li><a id="HeatManager-attr-hmRampMinDelta"></a><b>hmRampMinDelta</b><br>
          K, kleinere Sprünge werden nicht abgestuft (Default <code>1.5</code>).</li>
      <li><a id="HeatManager-attr-hmRampRooms"></a><b>hmRampRooms</b><br>
          nur diese Thermostate (leer = alle)</li>
    </ul>
  <br>
  <a id="HeatManager-attr-frost"></a>
  <h4>Regel frost (Grundtemperatur eines Heizkreises in Standby)</h4>
  <p>Gedacht für einen Heizkreis, der im Regler auf Standby steht, dessen Frostschutz am Regler aber nur über die Außentemperatur greift. Eingeschaltet wird nur aus <code>hmFrostModeIdle</code>; zurück nur, wenn die Regel selbst eingeschaltet hat und noch <code>hmFrostModeHeat</code> steht &ndash; eine Betriebsart von Hand bleibt unangetastet. Ist der Sensorwert älter als <code>hmFrostMaxAge</code>, wird nichts geschaltet und über <code>hmNotifyCmd</code> gemeldet (höchstens alle 6 h). Ist er älter als <code>hmFrostFailAge</code>, geht der Heizkreis in den <b>Notbetrieb</b> <code>hmFrostModeFail</code> (nicht über eine Betriebsart von Hand); liefert der Sensor wieder, entscheidet die Regel neu. Die Regel simuliert immer, bis sie in <code>hmLive</code> steht. Der Frostschutz des Reglers bleibt als Rückfallebene eingestellt.</p>
    <ul>
      <li><a id="HeatManager-attr-hmFrostSensor"></a><b>hmFrostSensor</b><br>
          Raumsensor <code>Gerät:Reading</code>; leer = Regel aus</li>
      <li><a id="HeatManager-attr-hmFrostModeReading"></a><b>hmFrostModeReading</b><br>
          Betriebsart des Heizkreises am Wärmeerzeuger (<code>hmHeater</code>) (Default <code>C06.Anlagenmodus_HK1</code>).</li>
      <li><a id="HeatManager-attr-hmFrostOn"></a><b>hmFrostOn</b><br>
          °C, darunter wird geheizt (Default <code>12</code>).</li>
      <li><a id="HeatManager-attr-hmFrostOff"></a><b>hmFrostOff</b><br>
          °C, ab hier wieder Ruhe (Default <code>14</code>).</li>
      <li><a id="HeatManager-attr-hmFrostModeHeat"></a><b>hmFrostModeHeat</b><br>
          Betriebsart zum Heizen (Default <code>Tag</code>).</li>
      <li><a id="HeatManager-attr-hmFrostModeIdle"></a><b>hmFrostModeIdle</b><br>
          Ruhe-Betriebsart (Default <code>Standby</code>).</li>
      <li><a id="HeatManager-attr-hmFrostMaxAge"></a><b>hmFrostMaxAge</b><br>
          Minuten; älterer Sensorwert &rarr; nichts schalten, melden (Default <code>120</code>).</li>
      <li><a id="HeatManager-attr-hmFrostFailAge"></a><b>hmFrostFailAge</b><br>
          Minuten ohne Sensorwert &rarr; Notbetrieb (Default <code>1440</code>).</li>
      <li><a id="HeatManager-attr-hmFrostModeFail"></a><b>hmFrostModeFail</b><br>
          Betriebsart im Notbetrieb (Default <code>Nacht</code>).</li>
    </ul>
  <br>
  <a id="HeatManager-readings"></a>
  <h3>Readings</h3>
  <table>
    <tr><th align="left">Bereich</th><th align="left">Readings</th></tr>
    <tr><td>Messung</td><td>valve_avg_now, valve_avg_24h, valve_max_room, cold_room, samples_24h, ramp_rooms, excluded_rooms</td></tr>
    <tr><td>Vorlauf</td><td>flow_now, flow_avg_24h, flow_min_24h, flow_max_24h</td></tr>
    <tr><td>curve</td><td>fine_current, fine_target, decision, verify, next_check</td></tr>
    <tr><td>tag</td><td>day_info, day_valve, day_cold, day_steps_today, day_last_step</td></tr>
    <tr><td>standby</td><td>standby_target, standby_since, standby_info</td></tr>
    <tr><td>frost</td><td>frost_state (aus|heizt|notbetrieb), frost_temp, frost_since, frost_info, frost_warned, frost_stale_since</td></tr>
    <tr><td>ofen</td><td>oven_state (aus|brennt|speichert), oven_insert, oven_tiles, oven_since, oven_prev_&lt;thermostat&gt;</td></tr>
    <tr><td>klima</td><td>clima_state, clima_info, clima_valve_avg, clima_starts_today, powerOutage</td></tr>
    <tr><td>sonne, saison, rampe</td><td>sun_forecast, sun_planned, sun_active, sun_base, season, season_count, season_info, rampe_info, rampe_today</td></tr>
    <tr><td>allgemein</td><td>last_action, sim_&lt;regel&gt;, error; versteckt .samples (Messwerte für den Neustart)</td></tr>
  </table>
</ul>

=end html
=cut
