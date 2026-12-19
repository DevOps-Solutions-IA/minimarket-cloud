use crate::contracts::{ConnectionState, DeviceInfo, ScaleCapabilities};
use crate::error::{ScaleError, TransportError};

/// Weight units supported for exact integer normalization to milligrams (`mg`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WeightUnit {
    Milligram,
    Gram,
    Kilogram,
    /// Commercial pound with explicit grams-per-pound (e.g. 500 g in Colombia).
    CommercialPound {
        grams_per_pound: u32,
    },
}

impl WeightUnit {
    pub fn colombian_pound() -> Self {
        Self::CommercialPound {
            grams_per_pound: 500,
        }
    }

    /// Number of milligrams per 1.0 unit, if valid.
    pub fn mg_per_unit(self) -> Result<i64, ScaleError> {
        match self {
            Self::Milligram => Ok(1),
            Self::Gram => Ok(1_000),
            Self::Kilogram => Ok(1_000_000),
            Self::CommercialPound { grams_per_pound } => {
                if grams_per_pound == 0 {
                    return Err(ScaleError::InvalidConfig {
                        detail: "grams_per_pound must be greater than 0".to_string(),
                    });
                }
                i64::from(grams_per_pound)
                    .checked_mul(1_000)
                    .ok_or(ScaleError::Overflow)
            }
        }
    }
}

/// Parses a decimal string in the given [`WeightUnit`] into exact milligrams without floating point.
pub fn parse_decimal_weight_to_mg(raw: &str, unit: WeightUnit) -> Result<i64, ScaleError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(ScaleError::InvalidDecimal {
            input: raw.to_string(),
        });
    }

    let (negative, unsigned) = if let Some(rest) = trimmed.strip_prefix('-') {
        (true, rest)
    } else if let Some(rest) = trimmed.strip_prefix('+') {
        (false, rest)
    } else {
        (false, trimmed)
    };

    if unsigned.is_empty() {
        return Err(ScaleError::InvalidDecimal {
            input: raw.to_string(),
        });
    }

    let (int_part, frac_part) = match unsigned.split_once('.') {
        Some((i, f)) => {
            if f.contains('.') || (i.is_empty() && f.is_empty()) {
                return Err(ScaleError::InvalidDecimal {
                    input: raw.to_string(),
                });
            }
            (i, f)
        }
        None => (unsigned, ""),
    };

    if !int_part.bytes().all(|b| b.is_ascii_digit())
        || !frac_part.bytes().all(|b| b.is_ascii_digit())
    {
        return Err(ScaleError::InvalidDecimal {
            input: raw.to_string(),
        });
    }

    let max_frac_digits: usize = match unit {
        WeightUnit::Milligram => 0,
        WeightUnit::Gram => 3,
        WeightUnit::Kilogram => 6,
        WeightUnit::CommercialPound { .. } => 3,
    };

    if frac_part.len() > max_frac_digits {
        return Err(ScaleError::InvalidDecimal {
            input: raw.to_string(),
        });
    }

    let whole: i64 = if int_part.is_empty() {
        0
    } else {
        int_part
            .parse::<i64>()
            .map_err(|_| ScaleError::InvalidDecimal {
                input: raw.to_string(),
            })?
    };

    let factor = unit.mg_per_unit()?;
    let mut total_mg = whole.checked_mul(factor).ok_or(ScaleError::Overflow)?;

    if !frac_part.is_empty() {
        let mut frac_val: i64 =
            frac_part
                .parse::<i64>()
                .map_err(|_| ScaleError::InvalidDecimal {
                    input: raw.to_string(),
                })?;
        let scale_pow = max_frac_digits - frac_part.len();
        for _ in 0..scale_pow {
            frac_val = frac_val.checked_mul(10).ok_or(ScaleError::Overflow)?;
        }
        if let WeightUnit::CommercialPound { grams_per_pound } = unit {
            // max_frac_digits == 3, so frac_val is in thousandths of a pound.
            // mg = (frac_val * grams_per_pound * 1000) / 1000 = frac_val * grams_per_pound
            frac_val = frac_val
                .checked_mul(i64::from(grams_per_pound))
                .ok_or(ScaleError::Overflow)?;
        }
        total_mg = total_mg.checked_add(frac_val).ok_or(ScaleError::Overflow)?;
    }

    if negative {
        total_mg = total_mg.checked_neg().ok_or(ScaleError::Overflow)?;
    }

    Ok(total_mg)
}

/// Stability state reported by a scale adapter.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StabilityState {
    Stable,
    Unstable,
    Motion,
    Overload,
    Underload,
}

impl StabilityState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Stable => "STABLE",
            Self::Unstable => "UNSTABLE",
            Self::Motion => "MOTION",
            Self::Overload => "OVERLOAD",
            Self::Underload => "UNDERLOAD",
        }
    }
}

/// Raw reading in exact milligrams before resolution normalization and business checks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RawScaleReading {
    pub gross_mg: i64,
    pub tare_mg: i64,
    pub stability: StabilityState,
}

/// Configuration for deterministic scale normalization.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScaleNormalizationConfig {
    /// Minimum scale step in milligrams (e.g. `1_000` for 1g, `5_000` for 5g).
    pub resolution_mg: u64,
    /// When true, rejects `Unstable` and `Motion` readings.
    pub require_stable: bool,
    /// When false, rejects readings whose normalized net weight is 0 mg.
    pub allow_zero_net: bool,
    /// Optional maximum capacity in milligrams.
    pub max_capacity_mg: Option<i64>,
}

impl Default for ScaleNormalizationConfig {
    fn default() -> Self {
        Self {
            resolution_mg: 1_000,
            require_stable: true,
            allow_zero_net: true,
            max_capacity_mg: None,
        }
    }
}

/// Normalized, validated scale reading in exact milligrams.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NormalizedWeight {
    pub gross_mg: i64,
    pub tare_mg: i64,
    pub net_mg: i64,
    pub resolution_mg: u64,
    pub stability: StabilityState,
}

/// Quantizes a non-negative milligram value to the nearest `resolution_mg` using half-up rounding.
pub fn quantize_half_up_mg(value_mg: i64, resolution_mg: u64) -> Result<i64, ScaleError> {
    if resolution_mg == 0 {
        return Err(ScaleError::InvalidResolution { resolution_mg });
    }
    if value_mg < 0 {
        return Err(ScaleError::NegativeGrossWeight { gross_mg: value_mg });
    }
    let res = i64::try_from(resolution_mg).map_err(|_| ScaleError::Overflow)?;
    let half = res / 2;
    let adjusted = value_mg.checked_add(half).ok_or(ScaleError::Overflow)?;
    let steps = adjusted / res;
    steps.checked_mul(res).ok_or(ScaleError::Overflow)
}

/// Validates and normalizes a raw scale reading according to `config`.
pub fn normalize_scale_reading(
    raw: RawScaleReading,
    config: &ScaleNormalizationConfig,
) -> Result<NormalizedWeight, ScaleError> {
    if config.resolution_mg == 0 {
        return Err(ScaleError::InvalidResolution {
            resolution_mg: config.resolution_mg,
        });
    }

    match raw.stability {
        StabilityState::Overload => return Err(ScaleError::Overload),
        StabilityState::Underload => return Err(ScaleError::Underload),
        StabilityState::Unstable | StabilityState::Motion => {
            if config.require_stable {
                return Err(ScaleError::UnstableReading {
                    state: raw.stability.as_str(),
                });
            }
        }
        StabilityState::Stable => {}
    }

    if raw.gross_mg < 0 {
        return Err(ScaleError::NegativeGrossWeight {
            gross_mg: raw.gross_mg,
        });
    }
    if raw.tare_mg < 0 {
        return Err(ScaleError::NegativeTare {
            tare_mg: raw.tare_mg,
        });
    }
    if raw.tare_mg > raw.gross_mg {
        return Err(ScaleError::TareExceedsGross {
            gross_mg: raw.gross_mg,
            tare_mg: raw.tare_mg,
        });
    }

    if let Some(max_cap) = config.max_capacity_mg {
        if max_cap <= 0 {
            return Err(ScaleError::InvalidConfig {
                detail: "max_capacity_mg must be greater than 0".to_string(),
            });
        }
        if raw.gross_mg > max_cap {
            return Err(ScaleError::Overload);
        }
    }

    let gross_mg = quantize_half_up_mg(raw.gross_mg, config.resolution_mg)?;
    let tare_mg = quantize_half_up_mg(raw.tare_mg, config.resolution_mg)?;

    if tare_mg > gross_mg {
        return Err(ScaleError::TareExceedsGross { gross_mg, tare_mg });
    }

    let net_mg = gross_mg.checked_sub(tare_mg).ok_or(ScaleError::Overflow)?;
    if !config.allow_zero_net && net_mg == 0 {
        return Err(ScaleError::ZeroNetWeight);
    }

    Ok(NormalizedWeight {
        gross_mg,
        tare_mg,
        net_mg,
        resolution_mg: config.resolution_mg,
        stability: raw.stability,
    })
}

/// Requires `required_consecutive` stable normalized readings within `tolerance_mg`
/// before confirming a settled weight.
#[derive(Debug, Clone)]
pub struct StabilityTracker {
    required_consecutive: usize,
    tolerance_mg: u64,
    last_net_mg: Option<i64>,
    streak: usize,
}

impl StabilityTracker {
    pub fn new(required_consecutive: usize, tolerance_mg: u64) -> Result<Self, ScaleError> {
        if required_consecutive == 0 {
            return Err(ScaleError::InvalidConfig {
                detail: "required_consecutive must be at least 1".to_string(),
            });
        }
        Ok(Self {
            required_consecutive,
            tolerance_mg,
            last_net_mg: None,
            streak: 0,
        })
    }

    pub fn current_streak(&self) -> usize {
        self.streak
    }

    pub fn reset(&mut self) {
        self.last_net_mg = None;
        self.streak = 0;
    }

    /// Observes a raw reading. Returns `Ok(Some(weight))` once `required_consecutive`
    /// consistent stable readings have been observed, `Ok(None)` while still settling,
    /// or `Err(...)` (resetting the streak) on invalid/unstable readings.
    pub fn observe(
        &mut self,
        raw: RawScaleReading,
        config: &ScaleNormalizationConfig,
    ) -> Result<Option<NormalizedWeight>, ScaleError> {
        let normalized = match normalize_scale_reading(raw, config) {
            Ok(w) => w,
            Err(err) => {
                self.reset();
                return Err(err);
            }
        };

        if normalized.stability != StabilityState::Stable {
            self.reset();
            return Err(ScaleError::UnstableReading {
                state: normalized.stability.as_str(),
            });
        }

        match self.last_net_mg {
            Some(prev) if prev.abs_diff(normalized.net_mg) <= self.tolerance_mg => {
                self.streak += 1;
            }
            _ => {
                self.streak = 1;
            }
        }
        self.last_net_mg = Some(normalized.net_mg);

        if self.streak >= self.required_consecutive {
            Ok(Some(normalized))
        } else {
            Ok(None)
        }
    }
}

/// Vendor-neutral contract for scale adapters.
pub trait ScaleAdapter {
    fn device_info(&self) -> &DeviceInfo;
    fn capabilities(&self) -> ScaleCapabilities;
    fn connection_state(&self) -> ConnectionState;
    fn read_raw(&mut self) -> Result<RawScaleReading, TransportError>;
    fn set_tare(&mut self, tare_mg: i64) -> Result<(), ScaleError>;
    fn zero(&mut self) -> Result<(), ScaleError>;

    fn read_normalized(
        &mut self,
        config: &ScaleNormalizationConfig,
    ) -> Result<NormalizedWeight, ScaleError> {
        let raw = self.read_raw()?;
        normalize_scale_reading(raw, config)
    }
}
