/**
 * JavaScript port of bigcat_mc/caobs/obsmanager/calibrator_classifier.py
 *
 * Evaluates ATCA calibrator quality ("good" / "ok" / "bad" / "unknown") per
 * (band, arrayGroup) using already-loaded CalDB JSON responses (details and
 * optional uv_points) with zero extra HTTP requests.
 */
(function (root, factory) {
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = factory();
  } else {
    root.CalibratorClassifier = factory();
  }
}(typeof self !== 'undefined' ? self : this, function () {
  'use strict';

  // Keep thresholds in sync with calibrator_classifier.py.
  var CONFIG = {
    VALID_BANDS: ['16cm', '4cm', '15mm', '7mm', '3mm'],
    DEFECT_THRESHOLDS: {
      '16cm': [1.0, 3.0, 8.0],
      '4cm': [0.8, 2.5, 6.0],
      '15mm': [1.5, 4.0, 10.0],
      '7mm': [2.5, 6.0, 15.0],
      '3mm': [5.0, 12.0, 30.0]
    },
    MIN_FLUX_JY: {
      '16cm': 0.60,
      '4cm': 0.55,
      '15mm': 0.50,
      '7mm': 0.50,
      '3mm': 0.80
    },
    DEFECT_HARD_BAD_PCT: {
      '16cm': 2.5,
      '4cm': 1.5,
      '15mm': 3.0,
      '7mm': 5.0,
      '3mm': 12.0
    },
    UV_MED_HARD_BAD_PCT: {
      '16cm': 2.5,
      '4cm': 0.90,
      '15mm': 0.90,
      '7mm': 0.90,
      '3mm': 2.5
    },
    UV_P90_HARD_BAD_PCT: {
      '16cm': 5.5,
      '4cm': 2.2,
      '15mm': 2.2,
      '7mm': 2.2,
      '3mm': 5.5
    },
    CP_THRESHOLDS: [0.30, 1.20, 3.50],
    CP_HARD_BAD_DEG: 1.50
  };

  function isFiniteNum(v) {
    return typeof v === 'number' && isFinite(v);
  }

  function roundTo(val, decimals) {
    var factor = Math.pow(10, decimals);
    return Math.round(val * factor) / factor;
  }

  function normalizeArrayGroup(arrayName) {
    if (!arrayName) {
      return 'unknown';
    }
    var a = String(arrayName).trim().toUpperCase();
    if (a === '6KM' || a === '6') {
      return '6km';
    }
    if (a === '1.5KM' || a === '1.5') {
      return '1.5km';
    }
    if (a === '750M' || a === '750') {
      return '750m';
    }
    if (a === '375M' || a === '375') {
      return '375m';
    }
    if (a.indexOf('6') === 0) {
      return '6km';
    }
    if (a.indexOf('1.5') === 0) {
      return '1.5km';
    }
    if (a.indexOf('750') === 0) {
      return '750m';
    }
    if (a.indexOf('EW') === 0 || a.indexOf('H') === 0 || a.indexOf('NS') === 0) {
      return '375m';
    }
    return a.toLowerCase();
  }

  function normalizeBand(band) {
    var b = String(band || '').trim().toLowerCase();
    if (CONFIG.VALID_BANDS.indexOf(b) === -1) {
      throw new Error("Unknown band '" + band + "'.");
    }
    return b;
  }

  function finiteVals(vals) {
    var out = [];
    for (var i = 0; i < vals.length; i++) {
      if (isFiniteNum(vals[i])) {
        out.push(vals[i]);
      }
    }
    return out;
  }

  function median(vals) {
    if (!vals || vals.length === 0) {
      return NaN;
    }
    var s = vals.slice().sort(function (a, b) { return a - b; });
    var mid = Math.floor(s.length / 2);
    if (s.length % 2 === 1) {
      return s[mid];
    }
    return (s[mid - 1] + s[mid]) / 2.0;
  }

  function percentile(sortedVals, frac) {
    if (!sortedVals || sortedVals.length === 0) {
      return NaN;
    }
    var idx = frac * (sortedVals.length - 1);
    var lo = Math.floor(idx);
    var hi = Math.ceil(idx);
    if (lo === hi) {
      return sortedVals[lo];
    }
    return sortedVals[lo] + (sortedVals[hi] - sortedVals[lo]) * (idx - lo);
  }

  function madFilter(values, zThresh) {
    if (typeof zThresh === 'undefined') {
      zThresh = 3.5;
    }
    var clean = finiteVals(values);
    if (clean.length < 4) {
      return { kept: clean, removed: 0 };
    }
    var med = median(clean);
    var absDevs = [];
    for (var i = 0; i < clean.length; i++) {
      absDevs.push(Math.abs(clean[i] - med));
    }
    var mad = median(absDevs);
    if (mad === 0.0) {
      return { kept: clean, removed: 0 };
    }
    var kept = [];
    var removed = 0;
    for (var j = 0; j < clean.length; j++) {
      var modZ = 0.6745 * (clean[j] - med) / mad;
      if (Math.abs(modZ) <= zThresh) {
        kept.push(clean[j]);
      } else {
        removed += 1;
      }
    }
    if (kept.length === 0) {
      return { kept: clean, removed: 0 };
    }
    return { kept: kept, removed: removed };
  }

  function piecewiseScore(value, good, ok, bad) {
    if (value <= 0.0) {
      return 100.0;
    }
    if (value <= good) {
      return 100.0 - 20.0 * (value / good);
    }
    if (value <= ok) {
      return 80.0 - 25.0 * ((value - good) / (ok - good));
    }
    if (value <= bad) {
      return 55.0 - 35.0 * ((value - ok) / (bad - ok));
    }
    var excess = (value - bad) / Math.max(bad, 1e-6);
    return Math.max(0.0, 20.0 * Math.exp(-excess));
  }

  function extractMeasurementMetrics(meas) {
    var fds = meas.fluxdensities || [];
    var fd = fds.length > 0 ? fds[0] : {};
    var vFlux = NaN;
    var defect = NaN;
    var v = parseFloat(fd.fluxdensity_vector_averaged);
    var s = parseFloat(fd.fluxdensity_scalar_averaged);
    if (isFiniteNum(v) && v > 0) {
      vFlux = v;
      if (isFiniteNum(s)) {
        defect = (s / v - 1.0) * 100.0;
      }
    }

    var cpAbsVals = [];
    var cpRatioVals = [];
    var freqs = meas.frequencies || [];
    for (var i = 0; i < freqs.length; i++) {
      var cps = freqs[i].closure_phases || [];
      var cp = cps.length > 0 ? cps[0] : {};
      var cpa = parseFloat(cp.closure_phase_average);
      if (isFiniteNum(cpa)) {
        cpAbsVals.push(Math.abs(cpa));
      }
      var cpr = parseFloat(cp.closure_phase_measured_rms);
      var cpt = parseFloat(cp.closure_phase_theoretical_rms);
      if (isFiniteNum(cpr) && isFiniteNum(cpt) && cpt > 0) {
        cpRatioVals.push(cpr / cpt);
      }
    }

    return {
      flux_jy: vFlux,
      defect_pct: defect,
      cp_abs_deg: cpAbsVals.length > 0 ? median(cpAbsVals) : NaN,
      cp_rms_ratio: cpRatioVals.length > 0 ? median(cpRatioVals) : NaN
    };
  }

  function analyzeUvResiduals(uvPoints, refFluxJy, band) {
    var pts = [];
    if (uvPoints && uvPoints.length) {
      for (var i = 0; i < uvPoints.length; i++) {
        var u = parseFloat(uvPoints[i].uv);
        var a = parseFloat(uvPoints[i].amp);
        if (isFiniteNum(u) && isFiniteNum(a)) {
          pts.push([u, a]);
        }
      }
    }
    if (pts.length === 0 || !isFiniteNum(refFluxJy) || refFluxJy <= 0) {
      return { n_points: pts.length, score: null };
    }

    var absAmps = [];
    for (var j = 0; j < pts.length; j++) {
      absAmps.push(Math.abs(pts[j][1]));
    }
    var filt = madFilter(absAmps, 4.0);
    var keptSorted = filt.kept.slice().sort(function (x, y) { return x - y; });
    var medPct = (median(keptSorted) / refFluxJy) * 100.0;
    var p90Pct = (percentile(keptSorted, 0.90) / refFluxJy) * 100.0;

    var ptsSorted = pts.slice().sort(function (x, y) { return x[0] - y[0]; });
    var q = Math.max(1, Math.floor(ptsSorted.length / 4));
    var shortAbs = [];
    var longAbs = [];
    for (var k = 0; k < q; k++) {
      shortAbs.push(Math.abs(ptsSorted[k][1]));
      longAbs.push(Math.abs(ptsSorted[ptsSorted.length - 1 - k][1]));
    }
    var diffPct = (Math.abs(median(shortAbs) - median(longAbs)) / refFluxJy) * 100.0;

    var p90Cap = CONFIG.UV_P90_HARD_BAD_PCT[band];
    var medCap = CONFIG.UV_MED_HARD_BAD_PCT[band];
    var sP90 = piecewiseScore(p90Pct, p90Cap * 0.35, p90Cap * 0.70, p90Cap * 1.15);
    var sMed = piecewiseScore(medPct, medCap * 0.35, medCap * 0.70, medCap * 1.15);
    var uvScore = 0.55 * sP90 + 0.45 * sMed;

    return {
      n_points: pts.length,
      n_outliers_removed: filt.removed,
      res_abs_med_pct: roundTo(medPct, 3),
      res_abs_p90_pct: roundTo(p90Pct, 3),
      short_long_diff_pct: roundTo(diffPct, 3),
      score: roundTo(uvScore, 1)
    };
  }

  function classifyFromData(source, arrayName, band, data) {
    var bandN = normalizeBand(band);
    var targetGroup = normalizeArrayGroup(arrayName);
    var allMeas = (data && data.details && data.details.measurements) ? data.details.measurements : [];

    var bandMeas = [];
    var arrMeas = [];
    for (var i = 0; i < allMeas.length; i++) {
      var m = allMeas[i];
      if (String(m.frequency_band || '').toLowerCase() === bandN) {
        bandMeas.push(m);
        if (normalizeArrayGroup(m.array || '') === targetGroup) {
          arrMeas.push(m);
        }
      }
    }

    var usedFallback = false;
    var selected;
    if (arrMeas.length > 0) {
      selected = arrMeas;
    } else if (bandMeas.length > 0) {
      selected = bandMeas;
      usedFallback = true;
    } else {
      return {
        source: source,
        array: arrayName,
        array_group: targetGroup,
        band: bandN,
        rating: 'unknown',
        is_good: false,
        score: null,
        confidence: 'none',
        reasons: ['No ' + bandN + ' measurements found in the ATCA calibrator database.']
      };
    }

    var fluxes = [];
    var defects = [];
    var cps = [];
    var rats = [];
    for (var j = 0; j < selected.length; j++) {
      var e = extractMeasurementMetrics(selected[j]);
      if (e.flux_jy > 0) {
        fluxes.push(e.flux_jy);
      }
      defects.push(e.defect_pct);
      cps.push(e.cp_abs_deg);
      rats.push(e.cp_rms_ratio);
    }

    var fluxFilt = madFilter(fluxes);
    var defFilt = madFilter(defects);
    var cpFilt = madFilter(cps);
    var ratFilt = madFilter(rats);

    var medFlux = median(fluxFilt.kept);
    var medDef = median(defFilt.kept);
    var medCp = median(cpFilt.kept);
    var medRat = median(ratFilt.kept);

    var reasons = [];
    if (usedFallback) {
      reasons.push('No measurements in ' + targetGroup + ' array; fell back to all ' + bandN + ' arrays.');
    }

    var subscores = {};
    var weights = {};

    if (isFiniteNum(medDef)) {
      var dt = CONFIG.DEFECT_THRESHOLDS[bandN];
      var defScore = piecewiseScore(Math.max(0.0, medDef), dt[0], dt[1], dt[2]);
      subscores.defect = roundTo(defScore, 1);
      weights.defect = 0.30;
      if (medDef <= dt[0]) {
        reasons.push('Low defect (' + medDef.toFixed(2) + '% median).');
      } else if (medDef <= dt[1]) {
        reasons.push('Moderate defect (' + medDef.toFixed(2) + '% median).');
      } else {
        reasons.push('High defect (' + medDef.toFixed(2) + '% median; off-centre flux or phase scatter).');
      }
    }

    if (isFiniteNum(medCp)) {
      var ct = CONFIG.CP_THRESHOLDS;
      var cpScore = piecewiseScore(medCp, ct[0], ct[1], ct[2]);
      if (isFiniteNum(medRat) && medCp > ct[0] && medRat > 3.0) {
        cpScore = Math.max(0.0, cpScore - Math.min(20.0, (medRat - 3.0) * 2.5));
      }
      subscores.closure_phase = roundTo(cpScore, 1);
      weights.closure_phase = 0.30;
      if (medCp <= ct[0]) {
        reasons.push('Closure phase near zero (' + medCp.toFixed(2) + ' deg median).');
      } else if (medCp <= ct[1]) {
        reasons.push('Moderate closure phase (' + medCp.toFixed(2) + ' deg median).');
      } else {
        reasons.push('Large closure phase (' + medCp.toFixed(2) + ' deg median; non-point structure).');
      }
    }

    var uvData = (data && data.uv && data.uv[bandN] && data.uv[bandN].uv_points)
      ? data.uv[bandN].uv_points : [];
    var uvInfo = analyzeUvResiduals(uvData, medFlux, bandN);
    if (uvInfo.score !== null) {
      subscores.uv_structure = uvInfo.score;
      weights.uv_structure = 0.40;
      var p90 = uvInfo.res_abs_p90_pct;
      var medUv = uvInfo.res_abs_med_pct;
      if (p90 <= CONFIG.UV_P90_HARD_BAD_PCT[bandN] * 0.5) {
        reasons.push('Flat residual UV amplitude (med ' + medUv.toFixed(2) + '%, p90 ' + p90.toFixed(2) + '% of flux).');
      } else if (p90 <= CONFIG.UV_P90_HARD_BAD_PCT[bandN]) {
        reasons.push('Mild residual UV structure (med ' + medUv.toFixed(2) + '%, p90 ' + p90.toFixed(2) + '% of flux).');
      } else {
        reasons.push('Significant residual UV structure (med ' + medUv.toFixed(2) + '%, p90 ' + p90.toFixed(2) + '% of flux).');
      }
    }

    var wKeys = Object.keys(weights);
    if (wKeys.length === 0) {
      return {
        source: source,
        array: arrayName,
        array_group: targetGroup,
        band: bandN,
        rating: 'unknown',
        is_good: false,
        score: null,
        confidence: 'none',
        reasons: ['Measurements exist but lack usable defect/closure-phase/UV metrics.']
      };
    }

    var totalW = 0.0;
    var weightedSum = 0.0;
    var minSub = Infinity;
    for (var k = 0; k < wKeys.length; k++) {
      var key = wKeys[k];
      totalW += weights[key];
      weightedSum += subscores[key] * weights[key];
      if (subscores[key] < minSub) {
        minSub = subscores[key];
      }
    }
    var score = weightedSum / totalW;

    var hardReasons = [];
    if (isFiniteNum(medFlux) && medFlux < CONFIG.MIN_FLUX_JY[bandN]) {
      hardReasons.push('Too faint for reliable phase calibration (' + medFlux.toFixed(2) + ' Jy < ' + CONFIG.MIN_FLUX_JY[bandN].toFixed(2) + ' Jy).');
    }
    if (isFiniteNum(medDef) && medDef > CONFIG.DEFECT_HARD_BAD_PCT[bandN]) {
      hardReasons.push('Defect ' + medDef.toFixed(2) + '% exceeds ' + bandN + ' safety cap (' + CONFIG.DEFECT_HARD_BAD_PCT[bandN].toFixed(1) + '%).');
    }
    if (isFiniteNum(medCp) && medCp > CONFIG.CP_HARD_BAD_DEG) {
      hardReasons.push('Closure phase ' + medCp.toFixed(2) + ' deg exceeds safety cap (' + CONFIG.CP_HARD_BAD_DEG.toFixed(2) + ' deg).');
    } else if (
      isFiniteNum(medCp) &&
      isFiniteNum(medRat) &&
      typeof uvInfo.res_abs_med_pct === 'number' &&
      medCp > 1.0 &&
      medRat > 12.0 &&
      uvInfo.res_abs_med_pct > 0.7
    ) {
      hardReasons.push('Significant closure phase (' + medCp.toFixed(2) + ' deg, RMS/theo=' + medRat.toFixed(1) + ') with UV residual (' + uvInfo.res_abs_med_pct.toFixed(2) + '%).');
    }
    if (typeof uvInfo.res_abs_med_pct === 'number') {
      if (uvInfo.res_abs_med_pct > CONFIG.UV_MED_HARD_BAD_PCT[bandN]) {
        hardReasons.push('Median UV residual ' + uvInfo.res_abs_med_pct.toFixed(2) + '% exceeds ' + bandN + ' safety cap (' + CONFIG.UV_MED_HARD_BAD_PCT[bandN].toFixed(2) + '%).');
      }
      if (uvInfo.res_abs_p90_pct > CONFIG.UV_P90_HARD_BAD_PCT[bandN]) {
        hardReasons.push('P90 UV residual ' + uvInfo.res_abs_p90_pct.toFixed(2) + '% exceeds ' + bandN + ' safety cap (' + CONFIG.UV_P90_HARD_BAD_PCT[bandN].toFixed(2) + '%).');
      }
    }

    var rating;
    if (hardReasons.length > 0) {
      rating = 'bad';
      reasons = reasons.concat(hardReasons);
    } else if (score >= 75.0 && minSub >= 55.0) {
      rating = 'good';
    } else if (score >= 48.0 && minSub >= 25.0) {
      rating = 'ok';
    } else {
      rating = 'bad';
    }

    var nSel = selected.length;
    var confidence;
    if (usedFallback || nSel === 1) {
      confidence = 'low';
    } else if (nSel < 5) {
      confidence = 'medium';
    } else {
      confidence = 'high';
    }

    if (defFilt.removed || cpFilt.removed) {
      reasons.push('Filtered outliers (MAD): ' + defFilt.removed + ' defect, ' + cpFilt.removed + ' closure-phase.');
    }

    return {
      source: source,
      array: arrayName,
      array_group: targetGroup,
      band: bandN,
      rating: rating,
      is_good: rating === 'good',
      score: roundTo(score, 1),
      confidence: confidence,
      subscores: subscores,
      metrics: {
        n_measurements: nSel,
        used_array_fallback: usedFallback,
        defect_outliers_removed: defFilt.removed,
        cp_outliers_removed: cpFilt.removed,
        median_flux_jy: isFiniteNum(medFlux) ? roundTo(medFlux, 3) : null,
        defect_med_pct: isFiniteNum(medDef) ? roundTo(medDef, 3) : null,
        cp_abs_med_deg: isFiniteNum(medCp) ? roundTo(medCp, 3) : null,
        cp_rms_ratio_med: isFiniteNum(medRat) ? roundTo(medRat, 2) : null,
        uv: uvInfo
      },
      reasons: reasons
    };
  }

  return {
    CONFIG: CONFIG,
    normalizeArrayGroup: normalizeArrayGroup,
    normalizeBand: normalizeBand,
    madFilter: madFilter,
    piecewiseScore: piecewiseScore,
    percentile: percentile,
    extractMeasurementMetrics: extractMeasurementMetrics,
    analyzeUvResiduals: analyzeUvResiduals,
    classifyFromData: classifyFromData
  };
}));
