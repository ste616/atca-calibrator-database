import matplotlib
import matplotlib.pyplot as plt
import pandas as pd
import numpy as np
import argparse
import sys
import math
from astropy.time import Time,TimeDelta

def fluxModel2Density(model, frequency):
    # Evaluate the flux density model "model" at the frequency
    # specified as "frequency" in MHz, to give a flux density
    # in Jy.
    f = frequency / 1000.0
    isLog = False
    if (model[-1] == 'log'):
        isLog = True
        f = math.log10(f)
    s = float(model[0])
    for i in xrange(1, len(model) - 1):
        s += float(model[i]) * f ** float(i)
    if (isLog):
        s = 10.0 ** s
    return s

def fluxModel2Slope(model, frequency):
    # Evaluate the flux density model "model" at the frequency
    # specified as "frequency" in MHz, to give a spectral index.
    f = frequency / 1000.0
    isLog = False
    if (model[-1] == 'log'):
        isLog = True
        f = math.log10(f)
    # How we get the slope depends on whether we have a log model.
    if (not isLog):
        # We can only have order 2 or below.
        if ((len(model) - 1) > 3):
            return None
        a = 0
        b = 0
        c = 0
        if (len(model) >= 2):
            a = float(model[0])
        if (len(model) >= 3):
            b = float(model[1])
        if (len(model) == 4):
            c = float(model[2])
        s = ((10.0 ** f) * (b + 2.0 ** (f + 1.0)) * (5.0 ** f) * c) / (a + (10.0 ** f) * (b + c * (10.0 ** f)))
        return s
    else:
        s = 0.0
        for i in xrange(1, len(model) - 1):
            s += float(model[i]) * float(i) * (f ** float(i - 1))
        return s

def bandName(freq):
    # Return the band name for the specified frequency, in MHz.
    ranges = { '16cm': [ 800.0, 3500.0 ],
               '4cm': [ 3500.0, 15000.0 ],
               '15mm': [ 15000.0, 27000.0 ],
               '7mm': [ 27000.0, 80000.0 ],
               '3mm': [ 80000.0, 120000.0 ] }
    for c in ranges:
        if ((freq >= ranges[c][0]) and
            (freq < ranges[c][1])):
            return c
    return None

def main(args):
    # Read in the data file.
    dataTable = pd.read_csv(args.file, delim_whitespace=True)

    if 'source' not in args:
        print "No source specified."
        sys.exit(-1)

    minMjd = args.min_mjd
    if (minMjd is None):
        minMjd = 0
    maxMjd = args.max_mjd
    if (maxMjd is None):
        maxMjd = 1e6

    badEpochs = args.exclude_epoch
    if (badEpochs is None):
        badEpochs = []
        
    # Extract the source.
    sourceTable = dataTable[(dataTable["source_name"] == args.source) &
                            (dataTable["observation_mjd_start"] >= minMjd) &
                            (dataTable["observation_mjd_start"] <= maxMjd)]

    matplotlib.rcParams.update({ 'font.size': 22 })
    
    fig, ax = plt.subplots()
    if (args.top_mjd):
        ax2 = ax.twiny()

    symbols = [ "o", "^", "s", "D", "*", "h" ]
    colours = [ "blue", "green", "red", "orange", "magenta", "black" ]

    cache_band = []
    cache_date = []
    cache_mjd = []
    cache_freq = []
    cache_flux = []
    cache_dflux = []
    
    for e in xrange(0, len(args.freq)):
        ef = float(args.freq[e])
        bn = bandName(ef)
        if (bn is not None):
            bandTable = sourceTable[sourceTable['frequency_band'] == bn]
            times = bandTable['observation_mjd_start'].tolist()
            epochs = bandTable['epoch_id'].tolist()
            jdtimes = np.array(times) + 2400000.5
            dtimes = Time(jdtimes, format='jd', scale='utc')
            #models = bandTable['band_fluxdensity_model'].tolist()
            models = bandTable['fluxdensity_fit_coeff'].tolist()
            if (args.plot_uncertainties):
                #uncertainties = bandTable['band_fluxdensity_scatter'].tolist()
                uncertainties = bandTable['fluxdensity_scatter'].tolist()
            y = []
            pt = ""
            pu = ""
            remeps = []
            for i in xrange(0, len(models)):
                if (epochs[i] in badEpochs):
                    # Don't look at this epoch.
                    remeps.append(i)
    
                m = models[i].split(",")
                if (("spectralindex" in args) and (args.spectralindex)):
                    y.append(fluxModel2Slope(m, ef))
                    pt = "spectral index"
                else:
                    y.append(fluxModel2Density(m, ef))
                    pt = "flux density"
                    pu = "Jy"

            # Get rid of the bad epochs.
            if len(dtimes) == 0:
                # Skip ahead.
                continue
            adtimes = dtimes.datetime
            ajtimes = dtimes.jd - 2400000.5
            adtimes = np.delete(adtimes, remeps, 0)
            ajtimes = np.delete(ajtimes, remeps, 0)
            y = np.delete(y, remeps, 0)
            if (args.top_mjd):
                # Make a top x-axis with MJD showing.
                ax2.plot(ajtimes, y, symbols[e], color=colours[e], markersize=8)
                #ax2.cla()
            if (args.plot_uncertainties):
                yu = np.delete(uncertainties, remeps, 0)

            if (args.plot_uncertainties):
                ax.errorbar(adtimes, y, yerr=yu, color=colours[e], fmt=symbols[e], label="%.1f MHz" % ef,
                            markersize=8)
            else:
                ax.plot(adtimes, y, symbols[e], color=colours[e], label="%.1f MHz" % ef, markersize=8)
            # Cache these values for later saving.
            for i in xrange(0, len(y)):
                cache_band.append(bn)
                cache_freq.append(args.freq[e])
                cache_date.append(adtimes[i])
                cache_mjd.append(atimes[i])
                cache_flux.append(y[i])
                cache_dflux.append(yu[i])
                
            # Calculate the average.
            mn = np.mean(y);
            print "Mean %s at %.1f MHz = %.3f %s (%d points)" % (pt, ef, mn, pu, len(y))
            if (pt == "flux density"):
                ny = np.array(y)
                nv = ny - mn
                nrms = np.sqrt(np.mean(np.square(nv)))
                print "RMS from mean at %.1f MHz = %.3f %s" % (ef, nrms, pu)
                print "M (%.1f MHz) = %.3f" % (ef, (nrms / mn))

    ax.set_xlabel("Date")
    if (("spectralindex" in args) and (args.spectralindex)):
        ax.set_ylabel("Spectral Index")
    else:
        ax.set_ylabel("Flux Density [Jy]")
    xmg, ymg = plt.margins()
    ax.margins(x=xmg + 0.05)
    ax2.margins(x=xmg + 0.05)
    #if (args.top_mjd):
    #    plt.margins(x=0.)
    # Add annotation arrows now.
    # Get the y-axis range.
    yy = ax.get_ylim()
    dy = yy[1] - yy[0]
    ty = yy[1] - 0.05 * dy
    ly = -0.2 * dy
    hl = -ly / 3.
    if args.upside_down:
        ty = yy[0] + 0.05 * dy
        ly = 0.2 * dy
        hl = ly / 3.
    xx = ax.get_xlim()
    dx = xx[1] - xx[0]
    arrow_params = { 'head_width': dx/20., 'head_length': hl, 'linewidth': 10 }
    if (args.date and len(args.date) > 0):
        arrowtimes = Time(args.date, format='iso', scale='utc')
        arrowdates = arrowtimes.datetime
        for i in xrange(0, len(arrowtimes)):
            swapdirection = False
            if (args.swap_direction and len(args.swap_direction) > 0):
                if (args.date[i] in args.swap_direction):
                    oty = ty
                    oly = ly
                    ohl = hl
                    swapdirection = True
                    if args.upside_down:
                        ty = yy[1] - 0.05 * dy
                        ly = -0.2 * dy
                        hl = -ly / 3.
                    else:
                        ty = yy[0] + 0.05 * dy
                        ly = 0.2 * dy
                        hl = ly / 3.
            ax.arrow(arrowdates[i], ty, 0, ly, color="forestgreen", **arrow_params)
            if swapdirection == True:
                ty = oty
                ly = oly
                hl = ohl
    if (args.non_date and len(args.non_date) > 0):
        arrowtimes = Time(args.non_date, format='iso', scale='utc')
        arrowdates = arrowtimes.datetime
        for i in xrange(0, len(arrowtimes)):
            swapdirection = False
            if (args.swap_direction and len(args.swap_direction) > 0):
                if (args.non_date[i] in args.swap_direction):
                    oty = ty
                    oly = ly
                    ohl = hl
                    swapdirection = True
                    if args.upside_down:
                        ty = yy[1] - 0.05 * dy
                        ly = -0.2 * dy
                        hl = -ly / 3.
                    else:
                        ty = yy[0] + 0.05 * dy
                        ly = 0.2 * dy
                        hl = ly / 3.
            ax.arrow(arrowdates[i], ty, 0, ly, color="red", **arrow_params)
            if swapdirection == True:
                ty = oty
                ly = oly
                hl = ohl
    
=======

    if (args.top_mjd):
        xmg, ymg = ax2.margins()
        ax2.margins(x=xmg + 0.05)
        dms = Time(ax2.get_xlim(), format='mjd', scale='utc')
        ax.set_xlim(dms.datetime)
    else:
        xmg, ymg = ax.margins()
        ax.margins(x=xmg + 0.05)
        
>>>>>>> e2500c22492e1f079687a1abc8ac8af995ecc4f2
    fig.set_size_inches(11.69, 8.27)
    if (not args.top_mjd):
        ax.legend(bbox_to_anchor=(0., 1.01, 1., .102), loc=3, fontsize=15,
                  ncol=len(args.freq), mode="expand", borderaxespad=0.)
    else:
        ax.legend(bbox_to_anchor=(0., 1.06, 1., .102), loc=3, fontsize=15,
                  ncol=len(args.freq), mode="expand", borderaxespad=0.)
        
#    fig.autofmt_xdate()
    # plt.show()
    ftype = "eps"
    if (args.save_png):
        ftype = "png"
    fname = "%s_plot.%s" % (args.source, ftype)
    fig.savefig(fname, dpi=100, bbox_inches='tight')

    # Output a file if asked to.
    if 'output_file' in args:
        # Sort the cache.
        slist = zip(cache_mjd, cache_freq, cache_date, cache_band, cache_flux, cache_dflux)
        slist.sort()
        scache_date = [ c for a,b,c,d,e,f in slist ]
        scache_mjd = [ a for a,b,c,d,e,f in slist ]
        scache_band = [ d for a,b,c,d,e,f in slist ]
        scache_freq = [ b for a,b,c,d,e,f in slist ]
        scache_flux = [ e for a,b,c,d,e,f in slist ]
        scache_dflux = [ f for a,b,c,d,e,f in slist ]
        with open(args.output_file, "w") as fp:
            fp.write("# Data for source: %s\n" % args.source)
            fp.write("# Data extracted from file: %s\n" % args.file)
            fp.write("# UTC Date, MJD, Band, Frequency (MHz), Flux Density (Jy), Uncertainty (Jy)\n")
            for i in xrange(0, len(cache_band)):
                fp.write("%.16s,%f,%s,%f,%f,%f\n" % (scache_date[i], scache_mjd[i], scache_band[i],
                                                     scache_freq[i], scache_flux[i], scache_dflux[i]))
        

# Get the command line arguments if we're called as a script.
if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("-f", "--file",
                        help="the name of the file to read")
    parser.add_argument("-F", "--freq", type=float, action="append",
                        help="add an evaluation frequency")
    parser.add_argument("-S", "--fluxdensity", action="store_true", default=True,
                        help="plot the flux densities")
    parser.add_argument("-a", "--spectralindex", action="store_true", default=False,
                        help="plot the spectral indices")
    parser.add_argument("-s", "--source",
                        help="the source of interest")
    parser.add_argument("-m", "--min-mjd", type=float,
                        help="the minimum MJD to plot")
    parser.add_argument("-x", "--max-mjd", type=float,
                        help="the maximum MJD to plot")
    parser.add_argument("-X", "--exclude-epoch", type=int, action="append",
                        help="an epoch number to exclude from the plot")
    parser.add_argument("-u", "--plot-uncertainties", action="store_true", default=False,
                        help="plot error bars for the scatter")
    parser.add_argument("-t", "--top-mjd", action="store_true", default=False,
                        help="display MJD on top x-axis")
    parser.add_argument("-p", "--save-png", action="store_true", default=False,
                        help="output a PNG rather than an EPS")
    parser.add_argument("-d", "--date", action="append",
                        help="add a green date arrow annotation yyyy-mm-dd")
    parser.add_argument("-D", "--non-date", action="append",
                        help="add a red date arrow annotation yyyy-mm-dd")
    parser.add_argument("-U", "--upside-down", action="store_true", default=False,
                        help="make any arrows upside down")
    parser.add_argument("-R", "--swap-direction", action="append",
                        help="swap direction of arrow at this date yyyy-mm-dd")
    parser.add_argument("-O", "--output-file",
                        help="the name of a text file to output with the computed flux densities")
    
    args = parser.parse_args()
    
    main(args)
