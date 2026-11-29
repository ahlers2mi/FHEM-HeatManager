#!/usr/bin/perl
#
# hmWarmDelta (v0.13.0): ein offenes Ventil zählt nicht für hmValveHigh, solange der
# Raumsensor den Raum auf oder über Soll zeigt.

use strict;
use warnings;
use File::Basename qw(dirname);
use Cwd qw(abs_path);
my $stub = dirname(abs_path(__FILE__)) . "/fhem_stub.pl";
require $stub;
our (%defs, %attr, $NOW, @CMDS);

my @D = qw(Sat Sun Mon Tue Wed Thu Fri);
# ganztägiges Profil mit einem Wert
sub profil {
    my ($t, $temp) = @_;
    my $idx = ((localtime($NOW))[6] + 1) % 7;
    set_rd($t, "weekprofile-$idx-$D[$idx]-temp", "$temp °C");
    set_rd($t, "weekprofile-$idx-$D[$idx]-time", "00:00-24:00");
    set_rd($t, "mode", "auto");
}
# 24 h: A mit Raumsensor, Soll $des, Raum $ta, Ventil $va; B normal
sub tag24 {
    my ($h, $des, $ta, $va) = @_;
    $h->{helper}{samples} = [];
    run_samples($h, 288, sub {
        profil("MAX_A", 20); profil("MAX_B", 20);
        set_rd("MAX_A", "desiredTemperature", $des); set_rd("MAX_A", "valveposition", $va);
        set_rd("MAX_B", "desiredTemperature", 20);   set_rd("MAX_B", "valveposition", 20);
        set_rd("SensA", "temperature", $ta);
    });
}

# wie tag24, aber das Profil von A passt zum Soll (sonst greift hmHandDelta)
sub tagw {
    my ($h, $des, $ta, $va) = @_;
    $h->{helper}{samples} = [];
    run_samples($h, 288, sub {
        profil("MAX_A", $des); profil("MAX_B", 20);
        set_rd("MAX_A", "desiredTemperature", $des); set_rd("MAX_A", "valveposition", $va);
        set_rd("MAX_B", "desiredTemperature", 20);   set_rd("MAX_B", "valveposition", 20);
        set_rd("SensA", "temperature", $ta);
    });
}

print "=== altes Verhalten (hmWarmDelta 99): Ventil 90 %, Raum über Soll -> +1 ===\n";
my $h = setup(hmRules => "curve", hmWarmDelta => 99);
tagw($h, 21, 22.4, 90);
HeatManager_Curve($h);
ok(rd("fine_target") == 1 && rd("valve_max_room") =~ /^MAX_A:90/, "Ziel +1 (" . rd("decision") . ")");

print "\n=== Standard (0 K): derselbe Tag -> zählt nicht, kein +1 ===\n";
$h = setup(hmRules => "curve");
tagw($h, 21, 22.4, 90);
HeatManager_Curve($h);
ok(rd("fine_target") == 0, "Ziel 0 (" . rd("decision") . ")");
ok(rd("valve_max_room") !~ /^MAX_A:90/, "valve_max_room bereinigt: " . rd("valve_max_room"));
ok(rd("valve_avg_24h") > 50, "Gesamtmittel unverändert (" . rd("valve_avg_24h") . ") - kein -1 durch die Hintertür");

print "\n=== Raum unter Soll, Ventil 90 % -> zählt weiter ===\n";
$h = setup(hmRules => "curve");
tagw($h, 21, 20.7, 90);
HeatManager_Curve($h);
ok(rd("fine_target") == 1 && rd("valve_max_room") =~ /^MAX_A:90/, "Ziel +1 (" . rd("decision") . ")");

print "\n=== genau auf Soll zählt als warm; mit hmWarmDelta 0.5 erst ab Soll + 0,5 ===\n";
$h = setup(hmRules => "curve");
tagw($h, 21, 21.0, 90);
HeatManager_Curve($h);
ok(rd("fine_target") == 0, "21,0 bei Soll 21: Ziel 0");
$h = setup(hmRules => "curve", hmWarmDelta => 0.5);
tagw($h, 21, 21.2, 90);
HeatManager_Curve($h);
ok(rd("fine_target") == 1, "21,2 bei Schwelle Soll + 0,5: Ziel +1");

print "\n=== Raum ohne Raumsensor: wie bisher ===\n";
$h = setup(hmRules => "curve");
$h->{helper}{samples} = [];
run_samples($h, 288, sub {
    profil("MAX_A", 20); profil("MAX_B", 20);
    set_rd("MAX_A", "desiredTemperature", 20); set_rd("MAX_A", "valveposition", 20);
    set_rd("MAX_B", "desiredTemperature", 20); set_rd("MAX_B", "valveposition", 90);
    set_rd("SensA", "temperature", 20.2);
});
HeatManager_Curve($h);
ok(rd("fine_target") == 1 && rd("valve_max_room") =~ /^MAX_B:90/, "MAX_B ohne Sensor: Ziel +1 (" . rd("decision") . ")");

print "\n=== halber Tag warm, halber Tag Bedarf: Mittel halbiert ===\n";
$h = setup(hmRules => "curve");
$h->{helper}{samples} = [];
my $i = 0;
run_samples($h, 288, sub {
    profil("MAX_A", 21); profil("MAX_B", 20);
    set_rd("MAX_A", "desiredTemperature", 21); set_rd("MAX_A", "valveposition", 90);
    set_rd("MAX_B", "desiredTemperature", 20); set_rd("MAX_B", "valveposition", 20);
    set_rd("SensA", "temperature", ($i++ < 144) ? 22.0 : 20.6);
});
HeatManager_Curve($h);
ok(rd("valve_max_room") =~ /^MAX_A:(4[0-9]|5[0-9])$/ && rd("fine_target") == 0, "valve_max_room " . rd("valve_max_room") . ", Ziel 0");

done();
