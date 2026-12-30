#!/usr/bin/perl -wT

use lib '/n/ste616/usr/lib/perl5/lib/perl5';
use CalDBweb;
use CalDB;
use CGI qw(:standard);
use Data::Dumper;
use Astro::Time;
use Astro::Coord;
use JSON;
use Fcntl qw(:flock O_RDWR O_CREAT);

use strict; use warnings;

# Rate-limiting configuration (sliding window per client IP).
my $RATE_LIMIT_FILE    = '/var/www/vhosts/www.narrabri.atnf.csiro.au/writeable/cgi-bin/obstools/caldb_ratelimit.json';
my $RATE_LIMIT_WINDOW  = 10;    # seconds
my $RATE_LIMIT_MAX_REQ = 30;    # max requests per IP per window
my $RATE_LIMIT_MAX_IPS = 2000;  # cap tracked IPs to bound state file size

sub get_client_ip {
    my $ip = '';
    if ($ENV{'atnf_from_realvirtual'}) {
        if (defined $ENV{'E_ATNF_Remote_IP'} && $ENV{'E_ATNF_Remote_IP'} ne '') {
            $ip = $ENV{'E_ATNF_Remote_IP'};
        } elsif (defined $ENV{'E_ATNF_Forwarded_For'} && $ENV{'E_ATNF_Forwarded_For'} ne '') {
            ($ip) = split /\s*,\s*/, $ENV{'E_ATNF_Forwarded_For'};
        }
    }
    if (!$ip && defined $ENV{'REMOTE_ADDR'}) {
        $ip = $ENV{'REMOTE_ADDR'};
    }
    $ip =~ s/^\s+|\s+$//g;
    # Only keep valid IPv4/IPv6 characters.
    return ($ip =~ /\A[0-9a-fA-F:.]+\z/) ? $ip : '';
}

sub check_rate_limit {
    my ($cgi) = @_;
    my $ip = get_client_ip();
    return 1 if (!$ip);
    # Allowlist internal CSIRO/ATNF hosts (Apache flag or known subnets) and localhost.
    return 1 if ($ENV{'atnf_local_computer'} || $ENV{'atnf_local_computers'});
    return 1 if ($ip eq '127.0.0.1' || $ip eq '::1' || $ip =~ /\A(?:150\.229|130\.155)\./);

    # Fail open if state file cannot be opened so rate-limiting never takes down the DB.
    my $fh;
    return 1 unless sysopen($fh, $RATE_LIMIT_FILE, O_RDWR | O_CREAT, 0600);
    if (!flock($fh, LOCK_EX)) {
        close($fh);
        return 1;
    }

    my $now = time();
    my $cutoff = $now - $RATE_LIMIT_WINDOW;
    local $/;
    my $raw = <$fh>;
    my $state = {};
    if (defined $raw && $raw ne '') {
        my $decoded = eval { decode_json($raw) };
        $state = $decoded if (!$@ && ref($decoded) eq 'HASH');
    }

    # Prune expired timestamps and empty IP buckets.
    for my $k (keys %$state) {
        if (ref($state->{$k}) ne 'ARRAY') {
            delete $state->{$k};
            next;
        }
        my @fresh = grep { $_ >= $cutoff } @{$state->{$k}};
        if (@fresh) {
            $state->{$k} = \@fresh;
        } else {
            delete $state->{$k};
        }
    }

    # Enforce hard cap on tracked IPs by dropping oldest buckets if needed.
    if (!exists $state->{$ip} && scalar(keys %$state) >= $RATE_LIMIT_MAX_IPS) {
        my @by_age = sort { $state->{$a}[-1] <=> $state->{$b}[-1] } keys %$state;
        my $drop = scalar(@by_age) - $RATE_LIMIT_MAX_IPS + 1;
        delete $state->{$by_age[$_]} for (0 .. $drop - 1);
    }

    my $hits = $state->{$ip} || [];
    my $allowed = (scalar(@$hits) < $RATE_LIMIT_MAX_REQ);
    if ($allowed) {
        push @$hits, $now;
        $state->{$ip} = $hits;
    }

    seek($fh, 0, 0);
    truncate($fh, 0);
    print $fh encode_json($state);
    close($fh);

    if (!$allowed) {
        print $cgi->header(
            -status                      => '429 Too Many Requests',
            -type                        => 'text/json',
            -retry_after                 => $RATE_LIMIT_WINDOW,
            -access_control_allow_origin => '*',
        );
        print encode_json({ error => 'Too many requests, please try again shortly.' });
        exit 0;
    }
    return 1;
}

my $in = CGI->new;
my %input = $in->Vars;

# Some info that isn't in the database.
my %quality =
    ( "atca-a" => "0 &lt; &#963; &lt; 0.02 arcsec [<a href=/calibrators/c007/atcat.html>AT.CAT</a>]",
      "atca-b" => "0.02 &lt; &#963; &lt; 0.10 arcsec [<a href=/calibrators/c007/atcat.html>AT.CAT</a>]",
      "atca-c" => "0.10 &lt; &#963; &lt; 0.25 arcsec [<a href=/calibrators/c007/atcat.html>AT.CAT</a>]",
      "atca-d" => "0.15 &lt; &#963; &lt; 0.50 arcsec",
      "atca-s" => "&#963; &gt; 0.25 arcsec [<a href=/calibrators/c007/atcat.html>AT.CAT</a>]",
      "vla-a"  => "&#963; &lt; 0.002 arcsec [VLA calibrator manual]",
      "vla-b"  => "0.002 &lt; &#963; &lt; 0.01 arcsec [VLA calibrator manual]",
      "vla-c"  => "0.01 &lt; &#963; &lt; 0.15 arcsec [VLA calibrator manual]",
      "vla-t"  => "&#963; &gt; 0.15 arcsec [VLA calibrator manual]",
      "lcs1" => "&#963; &lt; 0.003 arcsec [<a href=".&bibcode("2011MNRAS.414.2528P").">Petrov et al 2011</a>]",
      "fom" => "VLBI [<a href=".&bibcode("2003AJ....126.2562F").">Fomalont et al 2003</a>]",
      "wright" => "[<a href=http://www.parkes.atnf.csiro.au/databases/surveys/pmn/casouth.pdf>Wright et al 1997</a>]",
      "rojha" => "VLBI [<a href=".&bibcode("2004AJ....127.1791F").">Fey et al 2004</a> and".
      " <a href=".&bibcode("2004AJ....128.2593F").">Fey et al 2004</a>]",
      "crf2005b" => "VLBI [<a href=http://rorf.usno.navy.mil/solutions/>ICRF Ext2</a>]",
      "rorf" => "VLBI [<a href=".&bibcode("1995AJ....110..880J").">Johnston et al 1995</a>]");

my @months = ( 'JAN', 'FEB', 'MAR', 'APR', 'MAY', 'JUN',
	       'JUL', 'AUG', 'SEP', 'OCT', 'NOV', 'DEC' );

my ($nchanges, $source, $band, $radius, $mode, $epochid, $position);
my ($rarange, $decrange, $fluxlimit, $fluxlimitband, $allownomeasurements);
my ($projectcode, $showall, $ctype, $radec, $theta, $flimit, $frequencies, $mjd);

my $action = &sanitise_input($input{'action'});
#$action = "info";
#$input{'source'} = "j0321-3711";
#$action="names";
#$action="changes";
#$action = "band_fluxdensity";
#$action = "band_quality";
#$action = "band_timeseries";
#$action = "band_uvpoints";
#$input{'band'} = "4cm";
#$action="search";
#$input{'position'} = "12:56:11,-05:47:22";
#$input{'radius'} = 10;
#$input{'rarange'} = "21,2";
#$input{'decrange'} = "-40,0";
#$input{'flux_limit'} = 0.1;
#$input{'flux_limit_band'} = "4cm";
#$input{'allow_no_measurements'} = 0;
#$action = "epochs";
#$action = "epoch_summary";
#$action = "epoch_details";
#$input{'epoch_id'} = 5;
#$action = "source_all_details";
#$input{'source'} = "0420-625";
#$input{'mode'} = "cals";
#$input{'radec'} = "00:00:00.0,01:00:00.0";
#$input{'type'} = "galactic";
#$input{'theta'} = 20;
#$input{'flimit'} = 0.125;
#$input{'frequencies'} = "2100,2100";

if (defined $input{'mode'}) {
    $mode = &sanitise_input($input{'mode'});
}
check_rate_limit($in);
if (!$mode || $mode ne "cals") {
    print $in->header(-type => 'text/json',
	-access_control_allow_origin => '*');
}

my %output;


# Do our sanitisations.
if (defined $input{'source'}) {
    $source = &sanitise_input($input{'source'});
}
if (defined $input{'nchanges'}) {
    $nchanges = &sanitise_numeric_input($input{'nchanges'});
}
if (defined $input{'band'}) {
    $band = &sanitise_input($input{'band'});
}
if (defined $input{'radius'}) {
    $radius = &sanitise_numeric_input($input{'radius'});
}
if (defined $input{'epoch_id'}) {
    $epochid = &sanitise_numeric_input($input{'epoch_id'});
}
if (defined $input{'position'}) {
    $position = &sanitise_input($input{'position'});
}
if (defined $input{'rarange'}) {
    $rarange = &sanitise_input($input{'rarange'});
}
if (defined $input{'decrange'}) {
    $decrange = &sanitise_input($input{'decrange'});
}
if (defined $input{'flux_limit'}) {
    $fluxlimit = &sanitise_numeric_input($input{'flux_limit'});
}
if (defined $input{'flux_limit_band'}) {
    $fluxlimitband = &sanitise_input($input{'flux_limit_band'});
}
if (defined $input{'allow_no_measurements'}) {
    $allownomeasurements = &sanitise_numeric_input($input{'allow_no_measurements'});
}
if (defined $input{'showall'}) {
    $showall = &sanitise_numeric_input($input{'showall'});
}
if (defined $input{'projectcode'}) {
    $projectcode = &sanitise_input($input{'projectcode'});
}
if (defined $input{'type'}) {
    $ctype = &sanitise_input($input{'type'});
}
if (defined $input{'radec'}) {
    $radec = &sanitise_input($input{'radec'});
}
if (defined $input{'theta'}) {
    $theta = &sanitise_numeric_input($input{'theta'});
}
if (defined $input{'flimit'}) {
    $flimit = &sanitise_numeric_input($input{'flimit'});
}
if (defined $input{'frequencies'}) {
    $frequencies = &sanitise_input($input{'frequencies'});
}
if (defined $input{'mjd'}) {
    $mjd = &sanitise_numeric_input($input{'mjd'});
}

if ($action && $action eq 'info') {
    if (!$source) {
	$output{'error'} = "No source specified.";
    } else {
	%output = &get_information($source);
    }
} elsif ($action && $action eq 'names') {
    %output = &get_calibrator_names();
} elsif ($action && $action eq "changes") {
    %output = &get_recent_changes($nchanges);
} elsif ($action && $action eq "band_fluxdensity") {
    if (!$source ||
	!$band) {
	$output{'error'} = "No source or band specified.";
    } else {
	%output = &get_band_fluxdensity($source, $band);
    }
} elsif ($action && $action eq "band_quality") {
    if (!$source ||
	!$band) {
	$output{'error'} = "No source or band specified.";
    } else {
	%output = &get_band_quality($source, $band);
    }
} elsif ($action && $action eq "band_timeseries") {
    if (!$source ||
	!$band) {
	$output{'error'} = "No source or band specified.";
    } else {
	%output = &get_band_timeseries($source, $band);
    }
} elsif ($action && $action eq "band_uvpoints") {
    if (!$source ||
	!$band) {
	$output{'error'} = "No source or band specified.";
    } else {
	%output = &get_band_uvpoints($source, $band);
    }
} elsif ($action && $action eq "search") {
    if ((!$position ||
	 !$radius) &&
	(!$rarange ||
	 !$decrange)) {
	$output{'error'} = "No search parameters specified.";
    } else {
	if (!defined $allownomeasurements) {
	    $allownomeasurements = 1;
	}
	%output = &find_calibrators($position, $radius,
				    $rarange, $decrange,
				    $fluxlimit, $fluxlimitband,
				    $allownomeasurements, 0);
    }
} elsif ($action && $action eq "epochs") {
    my %options;
    if ($projectcode) {
	$options{'project'} = $projectcode;
    }
    if ($showall) {
	$options{'all'} = $showall;
    }
    %output = &get_epoch_list(\%options);
} elsif ($action && $action eq "epoch_summary") {
    if (!$epochid) {
	$output{'error'} = "No epoch ID specified.";
    } else {
	%output = &get_epoch_summary($epochid);
    }
} elsif ($action && $action eq "epoch_details") {
    if (!$epochid) {
	$output{'error'} = "No epoch ID specified.";
    } else {
	my %options;
	if ($showall) {
	    $options{'all'} = $showall;
	}
	%output = &get_epoch_data($epochid, \%options);
    }
} elsif ($action && $action eq "source_all_details") {
    if (!$source) {
	$output{'error'} = "No source specified.";
    } else {
	%output = &get_all_source_details($source);
    }
} elsif ($mode && $mode eq "cals") {
    # A request from the web scheduler.
    
    print "Content-type: text/xml\n";
    print "\n<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";
    print "<caltable>\n";
    print "<heading>The following table gives calibrator sources near ".
	$radec.". Note that the presence of a source in this table ".
	"does not necessarily mean it is a good calibrator for your purposes. ".
	"Please click on the link of a prospective calibrator to check its ".
	"suitability. Flux densities should be taken as a guide only. The ".
	"fluxes are taken from a variety of sources of differing accuracy. ".
	"Calibrator fluxes are often variable, perhaps significantly so.</heading>\n";
    # Convert Galactic coordinates into J2000 if required.
    if (($ctype) && ($ctype eq "galactic")) {
	my @posels = split(/\,/, $radec);
	my $plong = str2turn($posels[0], 'D');
	my $plat = str2turn($posels[1], 'D');
	my ($ora, $odec) = coord_convert($plong, $plat, 6, 4);
	my $sra = turn2str($ora, 'H', 1);
	my $sdec = turn2str($odec, 'D', 1);
	$radec = "$sra,$sdec";
    }

    &get_scheduler_info($radec, $theta,
			$flimit, $frequencies);
    print "</caltable>\n";
    exit;
} elsif ($action && $action eq "source_band_nearest") {
    if (!$source) {
	$output{'error'} = "No source specified.";
    } elsif (!$mjd) {
	$output{'error'} = "No reference MJD specified.";
    } elsif (!$band) {
	$output{'error'} = "No frequency band specified.";
    } else {
	%output = &get_date_flux_models($source, $mjd, 
					$band);
    }
} elsif ($action && $action eq "source_quality") {
    if (!$source) {
	$output{'error'} = "No source specified.";
    } else {
	%output = &get_source_quality($source);
    }
}


#print Dumper(%output);

my $json = JSON->new;
$json = $json->allow_blessed(1);
$json = $json->convert_blessed(1);

print $json->utf8->encode(\%output);

#print "\n";

exit;

sub get_source_quality {
    my $source = shift;

    my @qualities = CalDB::Calibrator->search_calibrator_quality($source);
    my %output;
    
    for (my $i = 0; $i <= $#qualities; $i++) {
	$output{$qualities[$i]->name} = { 
	    '6km' => { 
		'16cm' => $qualities[$i]->quality_6000_16,
		'4cm' => $qualities[$i]->quality_6000_4,
		'15mm' => $qualities[$i]->quality_6000_15,
		'7mm' => $qualities[$i]->quality_6000_7,
		'3mm' => $qualities[$i]->quality_6000_3
	    },'1.5km' => { 
		'16cm' => $qualities[$i]->quality_1500_16,
		'4cm' => $qualities[$i]->quality_1500_4,
		'15mm' => $qualities[$i]->quality_1500_15,
		'7mm' => $qualities[$i]->quality_1500_7,
		'3mm' => $qualities[$i]->quality_1500_3
	    },'750m' => { 
		'16cm' => $qualities[$i]->quality_750_16,
		'4cm' => $qualities[$i]->quality_750_4,
		'15mm' => $qualities[$i]->quality_750_15,
		'7mm' => $qualities[$i]->quality_750_7,
		'3mm' => $qualities[$i]->quality_750_3
	    },'375m' => { 
		'16cm' => $qualities[$i]->quality_375_16,
		'4cm' => $qualities[$i]->quality_375_4,
		'15mm' => $qualities[$i]->quality_375_15,
		'7mm' => $qualities[$i]->quality_375_7,
		'3mm' => $qualities[$i]->quality_375_3
	    }
	};
    }
    return %output;
}

sub get_scheduler_info {
    my $radec = shift;
    my $theta = shift;
    my $flimit = shift;
    my $frequencies = shift;

    # Use the already present routine to find calibrators.
    my $band = &freq2band($frequencies);
    my %joutput = &find_calibrators(
	$radec, $theta, undef, undef, $flimit, $band, 0, 1
	);
    # Figure out what frequencies we determine for.
    my @fs = split(/\,/, $frequencies);
    # Get the flux density models.
    my @matches = @{$joutput{'matches'}};
    my @smatches = sort { $a->{'angular_distance'} <=> $b->{'angular_distance'} } @matches;
    for (my $i = 0; $i <= $#smatches; $i++) {
	for (my $j = 0; $j <= $#{$smatches[$i]->{'flux_densities'}}; $j++) {
	    if ($smatches[$i]->{'flux_densities'}->[$j]->{'bandname'} eq $band) {
#		my @fdm = CalDB::FluxDensity->search(
#		    'meas_id' => $smatches[$i]->{'flux_densities'}->[$j]->{'measurement'}
#		    );
		my $ra = $smatches[$i]->{'rightascension'};
		$ra =~ s/^(.*\..).*$/$1/;
		my $dec = $smatches[$i]->{'declination'};
		$dec =~ s/^(.*\..).*$/$1/;
		my $os = sprintf "<source><name>%s</name><distance>%.2f</distance>".
		    "<rightascension>%s</rightascension><declination>%s</declination><ra>%s</ra>".
		    "<dec>%s</dec>", $smatches[$i]->{'name'},
		    ($smatches[$i]->{'angular_distance'} * 360), $ra, $dec,
		    $smatches[$i]->{'rightascension'}, $smatches[$i]->{'declination'};
		for (my $k = 0; $k <= $#fs; $k++) {
#		    my @coeffs = split(/\,/, $fdm[0]->fluxdensity_fit_coeff);
		    my @coeffs = split(/\,/, $smatches[$i]->{'flux_densities'}->[$j]->{'flux_coeffs'});
		    my $fluxd = &coeff2flux(
			\@coeffs,
			($fs[$k] / 1000)
			);
		    $os .= sprintf "<fflux%d>%.2f</fflux%d><ffreq%d>%s</ffreq%d>",
		    ($k + 1), $fluxd, ($k + 1), ($k + 1), $fs[$k], ($k + 1);
		}
		$os .= "</source>";
		print $os."\n";
	    }
	}
    }
}

sub get_date_flux_models {
    my $source = shift;
    my $mjd = shift;
    my $band = shift;

    # Find the nearest flux density models for a source in a particular
    # band. We will return the models measured before and after the MJD
    # we are supplied.
    
    # Start by getting the flux density list.
    my %output = (
	'source_name' => $source,
	'specified_mjd' => $mjd,
	'frequency_band' => $band
	);
    my @models = CalDB::Measurement->search_sourceband_fluxmodels(( $source, $band ));
    my $idx_before = -1;
    my $idx_after = -1;
    for (my $i = 0; $i <= $#models; $i++) {
	if ($models[$i]->observation_mjd_start < $mjd) {
	    $idx_before = $i;
	} elsif ($idx_after == -1) {
	    $idx_after = $i;
	    last;
	}
    }
    if ($idx_before >= 0) {
	my @cs = split(/\,/, $models[$idx_before]->fluxdensity_fit_coeff);
	$output{'fluxdensity_model_before'} = {
	    'mjd_start' => $models[$idx_before]->observation_mjd_start,
	    'integration' => $models[$idx_before]->observation_mjd_integration,
	    'fluxdensity_fit_coeff' => \@cs,
	    'fluxdensity_fit_scatter' => $models[$idx_before]->fluxdensity_fit_scatter
	};
    }
    if ($idx_after >= 0) {
	my @cs = split(/\,/, $models[$idx_after]->fluxdensity_fit_coeff);
	$output{'fluxdensity_model_after'} = {
	    'mjd_start' => $models[$idx_after]->observation_mjd_start,
	    'integration' => $models[$idx_after]->observation_mjd_integration,
	    'fluxdensity_fit_coeff' => \@cs,
	    'fluxdensity_fit_scatter' => $models[$idx_after]->fluxdensity_fit_scatter
	};
    }

    return %output;
}

sub get_all_source_details {
    my $source = shift;
    
    # Get pretty much all the information about a source.
    my %output = (
	'source_name' => $source,
	'measurements' => []
	);
    my @measurements = CalDB::Measurement->search_allinformation($source);
    for (my $j = 0; $j <= $#measurements; $j++) {
	my $meas = $measurements[$j];
	# Fill our hash.
	my @cs = split(/\,/, $meas->fluxdensity_fit_coeff);
	
	my %mres = (
	    'rightascension' => $meas->rightascension,
	    'declination' => $meas->declination,
	    'integration' => $meas->observation_mjd_integration,
	    'project_code' => $meas->project_code,
	    'array' => $meas->array,
	    'epoch_start' => $meas->mjd_start,
	    'frequency_band' => $meas->frequency_band,
	    'frequencies' => [],
	    'fluxdensities' => [ {
		'fluxdensity_vector_averaged' => $meas->fluxdensity_vector_averaged,
		'fluxdensity_scalar_averaged' => $meas->fluxdensity_scalar_averaged,
		'fluxdensity_fit_coeff' => \@cs,
		'fluxdensity_fit_scatter' => $meas->fluxdensity_fit_scatter,
		'phase_vector_averaged' => $meas->phase_vector_averaged
				 } ]
	    );
	my @f_first_channels = split(/\,/, $meas->f_first_channel);
	my @f_channel_intervals = split(/\,/, $meas->f_channel_interval);
	my @f_n_channels = split(/\,/, $meas->f_n_channels);
	my @f_closure_phase_averages = split(/\,/, $meas->f_closure_phase_average);
	my @f_closure_phase_measured_rms = split(/\,/, $meas->f_closure_phase_measured_rms);
	my @f_closure_phase_theoretical_rms = split(/\,/, $meas->f_closure_phase_theoretical_rms);
	for (my $i = 0; $i <= $#f_first_channels; $i++) {
	    my %fres = (
		'frequency_first' => $f_first_channels[$i],
		'frequency_interval' => $f_channel_intervals[$i],
		'nchans' => $f_n_channels[$i],
		'closure_phases' => [ {
		    'closure_phase_average' => $f_closure_phase_averages[$i],
		    'closure_phase_measured_rms' => $f_closure_phase_measured_rms[$i],
		    'closure_phase_theoretical_rms' => $f_closure_phase_theoretical_rms[$i]
				      } ] );
	    push @{$mres{'frequencies'}}, \%fres;
	}
	
	push @{$output{'measurements'}}, \%mres;
    }

    return %output;
}

sub find_calibrators {
    my $position = shift;
    my $radius = shift;
    my $rarange = shift;
    my $decrange = shift;
    my $flux_limit = shift;
    my $flux_limit_band = shift;
    my $allow_no_measurements = shift;
    my $scheduler_mode = shift;

    # Determine which mode to operate in.
    my $mode = "";
    if (defined $position && defined $radius) {
	$mode = "cone";
    } elsif (defined $rarange && defined $decrange) {
	$mode = "slab";
    }

    # Find all the calibrators with measurements within
    # a specified radius of the specified position, and
    # that optionally have their most recent flux brighter
    # than a specified flux limit in the specified band.
    my %output = (
	'search-parameters' => {
	    'flux_limit' => $flux_limit,
	    'flux_limit_band' => $flux_limit_band,
	    'allow_no_measurements' => ($allow_no_measurements) ?
		JSON::true : JSON::false
	},
	'matches' => []
	);
    if ($mode eq "cone") {
	$output{'search-parameters'}->{'position'} = $position;
	$output{'search-parameters'}->{'radius'} = $radius;
    } elsif ($mode eq "slab") {
	$output{'search-parameters'}->{'rarange'} = $rarange;
	$output{'search-parameters'}->{'decrange'} = $decrange;
    }

    my @pcals;

    my ($pos_ra, $pos_dec, $rturns, $sra_l, $sra_h, $sdec_l, $sdec_h);
    my ($low_ra, $high_ra, $low_dec, $high_dec);
    if ($mode eq "cone") {
	my @posels = split(/\,/, $position);
	$pos_ra = str2turn($posels[0], 'H');
	$pos_dec = str2turn($posels[1], 'D');
	my $sra = str2deg($posels[0], 'H');
	my $sdec = str2deg($posels[1], 'D');
	$sra_l = $sra - (1.5 * $radius);
	$sra_h = $sra + (1.5 * $radius);
	$sdec_l = $sdec - (1.5 * $radius);
	$sdec_h = $sdec + (1.5 * $radius);
	$rturns = $radius / 360;
    } elsif ($mode eq "slab") {
	$rarange =~ s/\s//g;
	$decrange =~ s/\s//g;
	($low_ra, $high_ra) = split(/\,/, $rarange);
	($low_dec, $high_dec) = split(/\,/, $decrange);
	$sra_l = $low_ra * 15;
	$sra_h = $high_ra * 15;
	$sdec_l = $low_dec;
	$sdec_h = $high_dec;
	# Convert everything to turns.
	$low_ra /= 24;
	$high_ra /= 24;
	$low_dec /= 360;
	$high_dec /= 360;
    }
    my @sql_args = ( $sdec_l, $sdec_h );
    if ($sra_l < 0) {
	push @sql_args, ($sra_l + 360);
	push @sql_args, 360;
	push @sql_args, 0;
	push @sql_args, $sra_h;
    } elsif ($sra_h > 360) {
	push @sql_args, $sra_l;
	push @sql_args, 360;
	push @sql_args, 0;
	push @sql_args, ($sra_h - 360);
    } else {
	if ($sra_h < $sra_l) {
	    push @sql_args, $sra_l;
	    push @sql_args, 360;
	    push @sql_args, 0;
	    push @sql_args, $sra_h;
	} else {
	    push @sql_args, $sra_l;
	    push @sql_args, $sra_h;
	    push @sql_args, $sra_l;
	    push @sql_args, $sra_h;
	}
    }
    my @cals;
    if ($scheduler_mode == 1 && $flux_limit_band eq "16cm") {
	@cals = CalDB::Calibrator->search_scheduler_position_16cm(@sql_args);
    } elsif ($scheduler_mode == 1 && $flux_limit_band eq "4cm") {
	@cals = CalDB::Calibrator->search_scheduler_position_4cm(@sql_args);
    } elsif ($scheduler_mode == 1 && $flux_limit_band eq "15mm") {
	@cals = CalDB::Calibrator->search_scheduler_position_15mm(@sql_args);
    } elsif ($scheduler_mode == 1 && $flux_limit_band eq "7mm") {
	@cals = CalDB::Calibrator->search_scheduler_position_7mm(@sql_args);
    } elsif ($scheduler_mode == 1 && $flux_limit_band eq "3mm") {
	@cals = CalDB::Calibrator->search_scheduler_position_3mm(@sql_args);
    } else {
#    if ($scheduler_mode == 0) {
	@cals = CalDB::Calibrator->search_position(@sql_args);
    }
    for (my $cc = 0; $cc <= $#cals; $cc++) {
	my $cal = $cals[$cc];
	# Get the calibrator's position.
	my $ra = str2turn($cal->rightascension, 'H');
	my $dec = str2turn($cal->declination, 'D');
	my $pos_diff = -100;
	if ($mode eq "cone") {
	    my $dec_diff = abs($pos_dec - $dec);
	    if ($dec_diff > $rturns) {
		# Separation too large.
		next;
	    }
	    # Apply a cosine correction.
	    my $avdec = ($dec + $pos_dec) / 2;
            my $ra_diff1 = ($ra - $pos_ra);
            my $ra_diff2 = (($ra - 1) - $pos_ra);
            my $ra_diff3 = ((1 + $ra) - $pos_ra);
            my $ura_diffa = (abs($ra_diff1) < abs($ra_diff2)) ? $ra_diff1 : $ra_diff2;
            my $ura_diff = (abs($ura_diffa) < abs($ra_diff3)) ? $ura_diffa : $ra_diff3;
	    my $ra_diff = $ura_diff * cos($avdec * 2 * 3.141592654);
	    $pos_diff = sqrt($ra_diff**2 + $dec_diff**2);
	    if ($pos_diff > $rturns) {
		next;
	    }
	} elsif ($mode eq "slab") {
	    my $ramatch = (($low_ra < $high_ra && $ra >= $low_ra && $ra <= $high_ra) ||
			   ($low_ra > $high_ra && ($ra >= $low_ra || $ra <= $high_ra)));
	    my $decmatch = ($dec >= $low_dec && $dec <= $high_dec);
	    if (!$ramatch || !$decmatch) {
		# Outside the area.
		next;
	    }
	}
	# Find all the measurements for this source.
	my @fluxdensities = split(/\,/, $cal->fluxdensities);
	my @fd_bands = split(/\,/, $cal->fluxdensities_bands);
	my @fd_meas = split(/\,/, $cal->measids);
	my @fd_coeffs;
	if ($scheduler_mode == 1) {
	    @fd_coeffs = split(/\//, $cal->fluxdensities_coeffs);
	}
	my %tres = (
	    'source_name' => $cal->name,
	    'rightascension' => $cal->rightascension,
	    'declination' => $cal->declination,
	    'flux_densities' => {}
	    );
	if ($mode eq "cone") {
	    $tres{'angular_distance'} = $pos_diff;
	}
	my @bands = ( '16cm', '4cm', '15mm', '7mm', '3mm' );
	for (my $i = 0; $i <= $#fluxdensities; $i++) {
	    $tres{'flux_densities'}->{$fd_bands[$i]} = {
		'flux_density' => $fluxdensities[$i],
		'measurement' => $fd_meas[$i],
		'flux_coeffs' => 0
	    };
	    if ($scheduler_mode == 1) {
		$tres{'flux_densities'}->{$fd_bands[$i]}->{'flux_coeffs'} = $fd_coeffs[$i];
	    }
	}
	my @bandsfound = keys %{$tres{'flux_densities'}};
	if ($allow_no_measurements == 0) {
	    if (($#bandsfound < 0) ||
		(defined $flux_limit_band &&
		 !defined $tres{'flux_densities'}->{$flux_limit_band})) {
		# We need to have at least one measurement to continue,
		# and potentially in a particular band.
		next;
	    }
	}
	if (defined $flux_limit_band &&
	    !defined $tres{'flux_densities'}->{$flux_limit_band}) {
	    next;
	} else {
	    if (defined $flux_limit_band &&
		defined $flux_limit &&
		$tres{'flux_densities'}->{$flux_limit_band}->{'flux_density'} < 
		$flux_limit) {
		next;
	    }
	    my %matchobj = (
		'name' => $cal->name,
		'rightascension' => $cal->rightascension,
		'declination' => $cal->declination,
		'flux_densities' => []
		);
	    if ($mode eq "cone") {
		$matchobj{'angular_distance'} = $tres{'angular_distance'};
	    }
	    for my $b (keys %{$tres{'flux_densities'}}) {
		push @{$matchobj{'flux_densities'}}, {
		    'bandname' => $b,
		    'frequency' => $tres{'flux_densities'}->{$b}->{'fd_frequency'},
		    'measurement' => $tres{'flux_densities'}->{$b}->{'measurement'},
		    'flux_coeffs' => $tres{'flux_densities'}->{$b}->{'flux_coeffs'},
		    'flux_density' => sprintf "%.3f", 
		    ($tres{'flux_densities'}->{$b}->{'flux_density'})
		};
	    }
	    push @{$output{'matches'}}, \%matchobj;
	}
    }
    
    return %output;
}

sub get_band_uvpoints {
    my $source = shift;
    my $band = shift;
    $source = lc $source;
    $band = lc $band;
    
    # Get the 5 most recent uv points for the specified source
    # in the specified band.
    my $measurements = CalDB::Measurement->search(
	'source_name' => $source,
	'frequency_band' => $band,
	'public' => 1,
	{ 'order_by' => 'observation_mjd_start DESC LIMIT 5' });
    my %output = ( 
	'source_name' => $source,
	'frequency_band' => $band,
	'uv_points' => [] );
    while (my $m = $measurements->next) {
	my @fd = $m->fluxdensities();
	my @uv = $fd[0]->uvpoints();
	for (my $i=0; $i<=$#uv; $i++) {
	    push @{$output{'uv_points'}},
	    { 'uv' => $uv[$i]->uvdistance_bin_centre,
	      'amp' => $uv[$i]->uvdistance_residual_amplitude };
	}
    }

    return %output;
}

sub get_band_timeseries {
    my $source = shift;
    my $band = shift;
    $source = lc $source;
    $band = lc $band;

    # Get all the flux models from the specified source
    # in the specified band and return them with the
    # time at which they were observed.
    my %output = (
	'source_name' => $source,
	'frequency_band' => $band,
	'time_series' => []
	);

    my $meas_iterator = CalDB::Measurement->search(
	'source_name' => $source,
	'frequency_band' => $band,
	'public' => 1
	);
    while (my $meas = $meas_iterator->next) {
	my $obs_mjd = ($meas->observation_mjd_start +
		       $meas->observation_mjd_end) / 2;
	my $flux_iterator = $meas->fluxdensities();
	while (my $flux = $flux_iterator->next) {
	    my @cs = split(/\,/, $flux->fluxdensity_fit_coeff);
	    push @{$output{'time_series'}}, {
		'observation_mjd' => $obs_mjd,
		'fluxdensity_coefficients' => \@cs,
		'fluxdensity_scatter' => $flux->fluxdensity_fit_scatter
	    };
	}
    }

    return %output;
}

sub get_band_quality {
    my $source = shift;
    my $band = shift;
    $source = lc $source;
    $band = lc $band;

    # Get the latest data for the specified source in
    # the specified band, and for all array sizes.
    my @arraysizes = ( '6km', '1.5km', '750m', '375m' );
    my @arrays = ( [ '6A', '6B', '6C', '6D' ],
		   [ '1.5A', '1.5B', '1.5C', '1.5D' ],
		   [ '750A', '750B', '750C', '750D' ],
		   [ 'EW367', 'EW352', 'H214', 'H168',
		     'H75', 'EW214', 'NS214' ] );

    my %output = (
	'source_name' => $source,
	'frequency_band' => $band
	);

    for (my $i=0; $i<=$#arraysizes; $i++) {
	my $sql = "";
	for (my $j=0; $j<=$#{$arrays[$i]}; $j++) {
	    if ($j > 0) {
		$sql .= "OR ";
	    }
	    $sql .= "array LIKE '".$arrays[$i]->[$j]."%' ";
	}
	$sql .= "ORDER BY mjd_start DESC";
#	print $sql."\n";
	my $latest_measurement = CalDB::Epoch->retrieve_from_sql($sql);
	my $f = 0;
	my $mit;
	while ($f == 0 &&
	       ($mit = $latest_measurement->next)) {
	    my $srcit = $mit->measurements('source_name' => $source,
					   'frequency_band' => $band,
					   'public' => 1);
	    if (my $src = $srcit->next) {
		$f = 1;
		$output{$arraysizes[$i]} = { 'defect' => -100,
					     'closure_phase' => -100 };
		my @fd = $src->fluxdensities();
		my $vec = $fd[0]->fluxdensity_vector_averaged;
		my $sca = $fd[0]->fluxdensity_scalar_averaged;
		$output{$arraysizes[$i]}->{'defect'} = (($sca / $vec) - 1) * 100;
		my @fq = $src->frequencies();
		my @clo = $fq[0]->closurephases();
		$output{$arraysizes[$i]}->{'closure_phase'} =
		    $clo[0]->closure_phase_average;
	    }
	}
    }

    return %output;
}

sub get_band_fluxdensity {
    my $source = shift;
    my $band = shift;
    $source = lc $source;
    $band = lc $band;

    # Get the latest flux density model fit for the
    # specified source in the specified band.
    my $latest_measurement = CalDB::Measurement->search(
	'source_name' => $source,
	'frequency_band' => $band,
	'public' => 1,
	{ 'order_by' => 'observation_mjd_start DESC' });
    my $latest_measid = $latest_measurement->next;
    my @fluxes;
    my %output = ( 'fluxdensity_coefficients' => [],
		   'fluxdensity_scatter' => 0,
		   'source_name' => $source,
		   'frequency_band' => $band );
    if (defined $latest_measid) {
	@fluxes = $latest_measid->fluxdensities();
	$output{'observation_mjd'} = ($latest_measid->observation_mjd_start +
				      $latest_measid->observation_mjd_end) / 2;
    } else {
	$output{'observation_mjd'} = 0.0;
    }
    my @cs;
    if ($#fluxes >= 0) {
	@cs = split(/\,/, $fluxes[0]->fluxdensity_fit_coeff);
	$output{'fluxdensity_scatter'} = $fluxes[0]->fluxdensity_fit_scatter;
    } else {
	$output{'fluxdensity_scatter'} = 0;
    }
    $output{'fluxdensity_coefficients'} = \@cs;

    return %output;
}

sub get_recent_changes {
    my $nc = shift;

    # Get a list of the most recent changes to the
    # calibrator database.
#    my $sql = "title != '' ORDER BY change_time DESC";
#    if (defined $nc) {
#	$sql .= " LIMIT ".$nc;
#    }
#    my @changes = CalDB::Change->retrieve_from_sql($sql);
    my @changes = CalDB::Change->search_public();

    my %output = ( 'changes' => [] );
    for (my $i=0; $i<=$#changes; $i++) {
	my $epochid = ($changes[$i]->epoch_id) ?
	    $changes[$i]->epoch_id->epoch_id : 'null';
	my $calid = ($changes[$i]->cal_id) ?
	    $changes[$i]->cal_id->cal_id : 'null';
	if ($calid ne 'null') {
	    # Find out the calibrator name.
	    my $calref = CalDB::Calibrator->retrieve($calid);
	    $calid = $calref->name;
	}
	push @{$output{'changes'}}, {
	    'time' => $changes[$i]->change_time,
	    'epoch_id' => $epochid,
	    'cal_id' => $calid,
	    'change_id' => $changes[$i]->change_id,
	    'title' => $changes[$i]->title,
	    'description' => $changes[$i]->description
	};
    }

    return %output;
}

sub get_epoch_list {
    my $optionsref = shift;

    # Get a list of all the epochs we have in the database.
    my @epochs = CalDB::Epoch->retrieve_all;

    my %output = ( 'epochs' => [] );
    for (my $i=0; $i<=$#epochs; $i++) {
	if (($optionsref && $optionsref->{'all'}) ||
	    $epochs[$i]->public == 1) {
	    if (!$optionsref || !$optionsref->{'project'} ||
		$optionsref->{'project'} eq $epochs[$i]->project_code) {
		push @{$output{'epochs'}}, {
		    'epoch_id' => $epochs[$i]->epoch_id,
		    'project_code' => $epochs[$i]->project_code,
		    'array' => $epochs[$i]->array,
		    'mjd_start' => $epochs[$i]->mjd_start,
		    'mjd_end' => $epochs[$i]->mjd_end
		};
	    }
	}
    }
    
    return %output;
}

sub get_epoch_summary {
    my $epoch_id = shift;

    # Determine the number of sources that were observed, and
    # the different bands.
    my %output = ( 
	'epoch_id' => $epoch_id,
	'nsources' => 0,
	'bands' => {} 
	);
    # Check first if a summary is already present.
    my $epoch = CalDB::Epoch->retrieve($epoch_id);
    if ($epoch) {
	my @summaries = $epoch->summaries();
	for (my $i=0; $i<=$#summaries; $i++) {
	    if ($summaries[$i]->frequency_band eq 'all') {
		$output{'nsources'} = $summaries[$i]->n_sources;
	    } else {
		$output{'bands'}->{$summaries[$i]->frequency_band} = 1;
	    }
	}
	if ($#summaries > 0) {
	    return %output;
	}
    }
    my %sources;
    my $meas_iterator = CalDB::Measurement->search(
	'epoch_id' => $epoch_id
	);
    while(my $meas = $meas_iterator->next) {
	if (!defined $sources{$meas->source_name}) {
	    $sources{$meas->source_name} = 1;
	}
	if (!defined $output{'bands'}->{$meas->frequency_band}) {
	    $output{'bands'}->{$meas->frequency_band} = 1;
	}
    }

    my @k = keys %sources;
    $output{'nsources'} = ($#k + 1);

    return %output;
}

sub get_epoch_data {
    my $epoch_id = shift;
    my $optionsref = shift;

    # Get a list of all the sources observed in an epoch,
    # and return their flux density fits for each band.
    my %output = ( 'epoch_id' => $epoch_id,
		   'sources' => {} );
    my $pubr = 1;
    if ($optionsref && $optionsref->{'all'} == 1) {
	$pubr = 0;
    }

    my $meas_iterator = CalDB::Measurement->search_data($epoch_id, $pubr);
    while (my $meas = $meas_iterator->next) {
	my @cs = split(/\,/, $meas->fluxdensity_fit_coeff);
	if (!defined $output{'sources'}->{$meas->source_name}) {
	    $output{'sources'}->{$meas->source_name} = {};
	}
	my $bnd = $meas->frequency_band;
	if ($meas->self_calibrated == 0) {
	    $bnd .= "-uncal";
	}
	$output{'sources'}->{$meas->source_name}->{$bnd} = {
	    'mjd_start' => $meas->observation_mjd_start,
	    'integration' => $meas->observation_mjd_integration,
	    'fluxdensity_coefficients' => \@cs,
	    'fluxdensity_scatter' => $meas->fluxdensity_fit_scatter,
	    'meas_id' => $meas->meas_id,
	    'fluxdensity_kstest_d' => $meas->kstest_d,
	    'fluxdensity_kstest_prob' => $meas->kstest_prob,
	    'fluxdensity_reduced_chisquare' => $meas->reduced_chisquare,
	    'self_calibrated' => $meas->self_calibrated
	};
    }

    return %output;
}

sub get_calibrator_names {
    # Get a list of all the calibrator names.
    # We make this available to make it easy to make an autocomplete
    # box on the web page.
    
    my $caliterator = CalDB::Calibrator->retrieve_all;
    my %output = ( 'names' => [] );

    while (my $cal = $caliterator->next) {
	push @{$output{'names'}}, $cal->name;
    }

    return %output;
}

sub get_information {
    my $source = shift;

    # Get information about the named source.
    my @calinfo = CalDB::Calibrator->search('name' => lc($source));

    my %output;
    if ($#calinfo == 0) {
	$output{'name'} = $calinfo[0]->name;
	$output{'rightascension'} = $calinfo[0]->rightascension;
	$output{'declination'} = $calinfo[0]->declination;
	$output{'notes'} = &txt2html($calinfo[0]->notes);
	$output{'catalogue'} = $calinfo[0]->catalogue;
	$output{'info'} = $calinfo[0]->info;
	$output{'vla_text'} = $calinfo[0]->vla_text;
	$output{'vla_text'} =~ s/manual/manual-obsolete/g;
	if ($calinfo[0]->info && $quality{$calinfo[0]->info}) {
	    $output{'quality'} = $quality{$calinfo[0]->info};
	} elsif ($calinfo[0]->info ne '') {
	    my $info=$calinfo[0]->info;
	    my ($post) = $info =~ m{\((\S+?)\)};
	    my ($pre) = $info =~ m{([^\(]+)};
	    $info = "[$pre]";
	    if($post){ 
		$post =~ s/x/&#963;/; 
		$post =~ s/</ &lt; /; 
		$post =~ s/>/ &gt; /; 
		$info = "$post arcsec $info";
	    }
	    $output{'quality'} = $info;
	}
    } elsif ($#calinfo < 0) {
	# The source hasn't got info in the calibrator list, but
	# we'll get information from the latest time it was observed.
	my $calit = CalDB::Measurement->search(
	    'source_name' => $source,
	    'public' => 1,
	    { 'order_by' => 'observation_mjd_start DESC' } );
	my $cal = $calit->next;
	if ($cal) {
	    $output{'name'} = $cal->source_name;
	    $output{'rightascension'} = $cal->rightascension;
	    $output{'declination'} = $cal->declination;
	    my ($d,$m,$y,$u) = mjd2cal($cal->observation_mjd_start);
	    $output{'notes'} = sprintf 
		"This source is not in the calibrator database. ".
		"The information presented here is from an observation on ".
		"%4d-%3s-%02d UTC.", $y, $months[$m - 1], $d;
	    $output{'catalogue'} = "none";
	    $output{'info'} = "N/A";
	    $output{'vla_text'} = "";
	}
    }

    return %output;
}

sub txt2html {
    my $txt = shift;
    
    $txt =~ s/\n/\<br\/\>/g;

    return $txt;
}

sub bibcode{
  my $mybib = shift;

  return "http://adsabs.harvard.edu/cgi-bin/nph-data_query?bibcode=".$mybib.
      "&db_key=AST&link_type=ABSTRACT";
}

sub coeff2flux {
    my $coeff = shift;
    my $freq = shift;

    my $s = $coeff->[0];
    my $lf = log($freq) / log(10);
    if ($coeff->[$#{$coeff}] ne 'log') {
	$lf = $freq;
    }
    for (my $i=1; $i<$#{$coeff}; $i++) {
	$s += $coeff->[$i] * $lf**$i;
    }
    if ($coeff->[$#{$coeff}] eq 'log') {
	$s = 10**$s;
    }
    return $s;
}

sub freq2band {
    my $freq = shift;

    if ($freq =~ /\,/) {
	my @fs = split(/\,/, $freq);
	$freq = $fs[0];
    }

    if ($freq < 4000) {
	return "16cm";
    } elsif ($freq < 12000) {
	return "4cm";
    } elsif ($freq < 30000) {
	return "15mm";
    } elsif ($freq < 60000) {
	return "7mm";
    } else {
	return "3mm";
    }
}

sub sanitise_input {
    my $u = shift;
    # We make sure bad characters don't get in here.
    my $goodchars = qr/[a-zA-Z0-9\:\+\-\_\,\.]/;
    my $badchars = qr/[^a-zA-Z0-9\:\+\-\_\,\.]/;

    $u =~ s/$badchars//g;

    if ($u =~ /$(goodchars)/) {
	$u = $1;
    }

    # Put in a length limit of 40 characters.
    if (length($u) > 40) {
	# This is bad and we kill it.
	$u = "";
    }
    
    return $u;
}

sub sanitise_numeric_input {
    my $n = shift;

    # First, sanitise like before.
    my $u = &sanitise_input($n);

    # Now ensure it is a number.
    if ($u =~ /^(\d+)$/) {
	$u = $1 + 0;
    }

    return $u;
}
