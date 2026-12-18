#!/usr/bin/perl

# This script is a master script for getting data files from ingest, loading them into Miriad
# and then flagging and calibrating them in the appropriate way for the calibrator database.

use strict;

sub freq_to_band {
    my $bfreq = shift;
    $bfreq += 0;

    if ($bfreq < 3000) {
	return "16cm";
    } elsif ($bfreq < 13000) {
	return "4cm";
    } elsif ($bfreq < 29000) {
	return "15mm";
    } elsif ($bfreq < 55000) {
	return "7mm";
    } elsif ($bfreq < 120000) {
	return "3mm";
    } else {
	return "unknown";
    }
}

# Some command-line arguments.
my %arguments;
$arguments{'project'} = "C007";
$arguments{'reductionargs'} = {
    "fluxcal" => "1934-638",
	"nfbin" => 15,
	"mfcal-edge" => 0,
	"no-xyvary" => -1
};
for (my $i = 0; $i <= $#ARGV; $i++) {
    if ($ARGV[$i] eq "--project") {
	$i++;
	$arguments{'project'} = $ARGV[$i];
    } elsif ($ARGV[$i] eq "--date") {
	$i++;
	push @{$arguments{'dates'}}, $ARGV[$i];
    } elsif ($ARGV[$i] =~ /^\-\-/) {
	# Probably an argument for the reduction script.
	my $arg = $ARGV[$i];
	$arg =~ s/^\-\-(.*)$/$1/;
	my $val = -1;
	if ($ARGV[$i + 1] !~ /^\-\-/) {
	    # This comes along with a value.
	    $val = $ARGV[$i + 1];
	    $i++;
	}
	$arguments{'reductionargs'}->{'arg'} = $val;
    }
}

if ($arguments{'project'} eq "") {
    print "No project specified!\n";
    exit;
}

if (!defined $arguments{'dates'}) {
    print "No dates specified!\n";
    exit;
}

# Search for the matching BIGCAT datasets.
my $BIGCAT_ASDM_DIR = "/DATA/BIGCAT_1";
# Create a list of datasets matching the pattern.
my @matchsets;
my @loadsets;
for (my $i = 0; $i <= $#{$arguments{'dates'}}; $i++) {
    my @dsets = glob($BIGCAT_ASDM_DIR."/".$arguments{'dates'}->[$i]."_*_".$arguments{'project'});
    for (my $j = 0; $j <= $#dsets; $j++) {
	my $rdset = $dsets[$j];
	$rdset =~ s/^(.*)\/(.*)$/$1\/\.\/$2/;
	my $rlset = $dsets[$j];
	$rlset =~ s/^(.*)\/(.*)$/$2/;
	# Check if it has a raw/raw.fixed directory and an ASDM.xml inside that.
	my $dsdir = "raw";
	if (-d $dsets[$j]."/raw.fixed") {
	    $dsdir = "raw.fixed";
	}
	my $cdsdir = $dsets[$j]."/".$dsdir;
	$rdset .= "/".$dsdir;
	if (-d $cdsdir && -e $cdsdir."/ASDM.xml" && -d $cdsdir."/ASDMBinary") {
	    print "Found matching dataset ".$cdsdir."\n";
	    push @matchsets, $rdset;
	    push @loadsets, $rlset;
	} else {
	    print "Dataset doesn't look correct, skipping...\n";
	}
    }
}

if ($#matchsets < 0) {
    print "No matching datasets found!\n";
    exit;
}

# Create the required directory if required.
my $rdir = "/data/CETUS_4/ste616/".$arguments{'project'}."/".$arguments{'dates'}->[0];
print "Reduction directory is ".$rdir."\n";
if (!-d $rdir) {
    print " directory doesn't exist, making...\n";
    system "mkdir -p $rdir";
} else {
    print " directory already exists\n";
}


# Construct the rsync command for the matching sets.
print "Copying data...\n";
for (my $i = 0; $i <= $#matchsets; $i++) {
    my $rsync_cmd = "rsync --progress -aR ".$matchsets[$i]." ".$rdir."/";
    print $rsync_cmd."\n";
    system $rsync_cmd;
}
print "Copy complete.\n";

# Change into the directory.
chdir $rdir;

# Load the data.
my $oset = lc($arguments{'project'})."_".$arguments{'dates'}->[0].".uv";
print "Output Miriad set will be ".$oset."\n";
if (-d $oset) {
    print " dataset exists, deleting\n";
    system "rm -rf $oset";
}
my $asdmlod_cmd = "asdmlod in=".join(',', @loadsets)." out=".$oset." options=noauto";
print $asdmlod_cmd."\n";
system $asdmlod_cmd;

# Create the secondary directory.
my $bdir = "v3";
if (-d $bdir) {
    print "Secondary directory exists, deleting.\n";
    system "rm -rf ".$bdir;
}
system "mkdir $bdir";

chdir $bdir;

# Split the dataset.
my $splitcmd1 = "uvsplit vis=../".$oset." options=nosource \"select=-shadow(22.5)\"";
print $splitcmd1."\n";
system $splitcmd1;

my @fsets = glob("uvsplit.*");
if ($#fsets < 0) {
    print "No data was split from main file!\n";
    exit;
}

# Determine what bands are present.
my @fbands;
my %bands_present;
for (my $i = 0; $i <= $#fsets; $i++) {
    my $fq = $fsets[$i];
    $fq =~ s/.*\.(.*)$/$1/;
    my $fb = &freq_to_band($fq);
    push @fbands, $fb;
    $bands_present{$fb} = 1;
}

# Do initial flagging.
for (my $i = 0; $i <= $#fsets; $i++) {
    my $pgflag_cmd = "pgflag vis=".$fsets[$i]." stokes=i,q,u,v device=/xs flagpar=8,5,5,3,6,3 \"command=<b\" options=nodisp";
    print $pgflag_cmd."\n";
    system $pgflag_cmd;
}

# Make the necessary band directories.
for my $band (keys %bands_present) {
    print "Data contains data in band ".$band."\n";
    if (-d $band) {
	print "Band directory ".$band." already exists, deleting.\n";
	system "rm -rf $band";
    }
    system "mkdir ".$band;
}

# Now split all the data into sources.
for (my $i = 0; $i <= $#fsets; $i++) {
    if (!-d $fbands[$i]) {
	print "Expected to see directory ".$fbands[$i].", but not present!\n";
	exit;
    }

    chdir $fbands[$i];

    my $splitcmd2 = "uvsplit vis=../".$fsets[$i];
    print $splitcmd2."\n";
    system $splitcmd2;
    
    chdir "..";
}

# And now run the pipeline for each band.
my $pipeline = "/h/ste616/usr/bin/auto_cabb_c007_renewmethod.pl";
for my $band (keys %bands_present) {
    if (!-d $band) {
	print "Expected to see directory ".$band.", but not present!\n";
	exit;
    }

    chdir $band;

    my $pcmd = $pipeline;
    for my $arg (keys %{$arguments{'reductionargs'}}) {
	if ($arguments{'reductionargs'}->{$arg} == -1) {
	    # No value, just the argument.
	    $pcmd .= " --".$arg;
	} else {
	    $pcmd .= " --".$arg." ".$arguments{'reductionargs'}->{$arg};
	}
    }

    print $pcmd."\n";
    system $pcmd;
    
    chdir "..";
}

print "Pipeline run complete.\n";
