use hardware_bridge::{
    normalize_scale_reading, parse_decimal_weight_to_mg, quantize_half_up_mg, ConnectionState,
    DeviceId, DeviceInfo, DeviceKind, NormalizedWeight, RawScaleReading, ScaleAdapter,
    ScaleCapabilities, ScaleError, ScaleNormalizationConfig, StabilityState, StabilityTracker,
    TransportError, WeightUnit, PROTOCOL_VERSION,
};

struct SyntheticScale {
    info: DeviceInfo,
    caps: ScaleCapabilities,
    state: ConnectionState,
    next_reading: Result<RawScaleReading, TransportError>,
    tare_mg: i64,
}

impl SyntheticScale {
    fn new(next_reading: Result<RawScaleReading, TransportError>) -> Self {
        Self {
            info: DeviceInfo {
                id: DeviceId::new("scale-sim-01").unwrap(),
                kind: DeviceKind::Scale,
                label: "Synthetic Bench Scale".to_string(),
                protocol_version: PROTOCOL_VERSION,
            },
            caps: ScaleCapabilities {
                supports_tare: true,
                supports_zero: true,
                resolution_mg: 5_000,
                max_capacity_mg: Some(30_000_000),
            },
            state: ConnectionState::Ready,
            next_reading,
            tare_mg: 0,
        }
    }
}

impl ScaleAdapter for SyntheticScale {
    fn device_info(&self) -> &DeviceInfo {
        &self.info
    }

    fn capabilities(&self) -> ScaleCapabilities {
        self.caps
    }

    fn connection_state(&self) -> ConnectionState {
        self.state
    }

    fn read_raw(&mut self) -> Result<RawScaleReading, TransportError> {
        match &self.next_reading {
            Ok(r) => Ok(*r),
            Err(err) => {
                if err.is_disconnection() {
                    self.state = ConnectionState::Disconnected;
                }
                Err(err.clone())
            }
        }
    }

    fn set_tare(&mut self, tare_mg: i64) -> Result<(), ScaleError> {
        if tare_mg < 0 {
            return Err(ScaleError::NegativeTare { tare_mg });
        }
        self.tare_mg = tare_mg;
        Ok(())
    }

    fn zero(&mut self) -> Result<(), ScaleError> {
        self.tare_mg = 0;
        Ok(())
    }
}

#[test]
fn parses_exact_decimal_weights_and_rejects_malformed() {
    assert_eq!(
        parse_decimal_weight_to_mg("1.250", WeightUnit::Kilogram),
        Ok(1_250_000)
    );
    assert_eq!(
        parse_decimal_weight_to_mg("0.000005", WeightUnit::Kilogram),
        Ok(5)
    );
    assert_eq!(
        parse_decimal_weight_to_mg("250.5", WeightUnit::Gram),
        Ok(250_500)
    );
    assert_eq!(
        parse_decimal_weight_to_mg("2.5", WeightUnit::colombian_pound()),
        Ok(1_250_000)
    );

    assert!(matches!(
        parse_decimal_weight_to_mg("", WeightUnit::Kilogram),
        Err(ScaleError::InvalidDecimal { .. })
    ));
    assert!(matches!(
        parse_decimal_weight_to_mg("1.2.3", WeightUnit::Kilogram),
        Err(ScaleError::InvalidDecimal { .. })
    ));
    assert!(matches!(
        parse_decimal_weight_to_mg("1.2345", WeightUnit::Gram),
        Err(ScaleError::InvalidDecimal { .. })
    ));
    assert!(matches!(
        parse_decimal_weight_to_mg("12e3", WeightUnit::Gram),
        Err(ScaleError::InvalidDecimal { .. })
    ));
}

#[test]
fn normalizes_gross_tare_net_with_resolution_quantization() {
    let config = ScaleNormalizationConfig {
        resolution_mg: 5_000, // 5g steps
        require_stable: true,
        allow_zero_net: false,
        max_capacity_mg: Some(30_000_000),
    };

    // Half-up rounding: 1_252_500 mg -> 1_255_000 mg; 152_499 mg -> 150_000 mg
    let raw = RawScaleReading {
        gross_mg: 1_252_500,
        tare_mg: 152_499,
        stability: StabilityState::Stable,
    };

    let normalized = normalize_scale_reading(raw, &config).unwrap();
    assert_eq!(
        normalized,
        NormalizedWeight {
            gross_mg: 1_255_000,
            tare_mg: 150_000,
            net_mg: 1_105_000,
            resolution_mg: 5_000,
            stability: StabilityState::Stable,
        }
    );
    assert_eq!(quantize_half_up_mg(2_500, 5_000), Ok(5_000));
    assert_eq!(quantize_half_up_mg(2_499, 5_000), Ok(0));
}

#[test]
fn rejects_negative_unstable_tare_exceeding_gross_and_capacity() {
    let config = ScaleNormalizationConfig {
        resolution_mg: 1_000,
        require_stable: true,
        allow_zero_net: false,
        max_capacity_mg: Some(10_000_000),
    };

    assert_eq!(
        normalize_scale_reading(
            RawScaleReading {
                gross_mg: -1,
                tare_mg: 0,
                stability: StabilityState::Stable,
            },
            &config
        ),
        Err(ScaleError::NegativeGrossWeight { gross_mg: -1 })
    );

    assert_eq!(
        normalize_scale_reading(
            RawScaleReading {
                gross_mg: 500_000,
                tare_mg: -10,
                stability: StabilityState::Stable,
            },
            &config
        ),
        Err(ScaleError::NegativeTare { tare_mg: -10 })
    );

    assert_eq!(
        normalize_scale_reading(
            RawScaleReading {
                gross_mg: 500_000,
                tare_mg: 500_001,
                stability: StabilityState::Stable,
            },
            &config
        ),
        Err(ScaleError::TareExceedsGross {
            gross_mg: 500_000,
            tare_mg: 500_001
        })
    );

    assert_eq!(
        normalize_scale_reading(
            RawScaleReading {
                gross_mg: 500_000,
                tare_mg: 0,
                stability: StabilityState::Unstable,
            },
            &config
        ),
        Err(ScaleError::UnstableReading { state: "UNSTABLE" })
    );

    assert_eq!(
        normalize_scale_reading(
            RawScaleReading {
                gross_mg: 10_000_001,
                tare_mg: 0,
                stability: StabilityState::Stable,
            },
            &config
        ),
        Err(ScaleError::Overload)
    );

    assert_eq!(
        normalize_scale_reading(
            RawScaleReading {
                gross_mg: 100_000,
                tare_mg: 100_000,
                stability: StabilityState::Stable,
            },
            &config
        ),
        Err(ScaleError::ZeroNetWeight)
    );

    assert_eq!(
        normalize_scale_reading(
            RawScaleReading {
                gross_mg: 100_000,
                tare_mg: 0,
                stability: StabilityState::Stable,
            },
            &ScaleNormalizationConfig {
                resolution_mg: 0,
                ..config
            }
        ),
        Err(ScaleError::InvalidResolution { resolution_mg: 0 })
    );
}

#[test]
fn stability_tracker_requires_consecutive_settled_readings() {
    let config = ScaleNormalizationConfig::default();
    let mut tracker = StabilityTracker::new(3, 0).unwrap();

    let s1 = RawScaleReading {
        gross_mg: 500_000,
        tare_mg: 0,
        stability: StabilityState::Stable,
    };
    let unstable = RawScaleReading {
        gross_mg: 500_000,
        tare_mg: 0,
        stability: StabilityState::Motion,
    };

    assert_eq!(tracker.observe(s1, &config), Ok(None));
    assert_eq!(tracker.current_streak(), 1);

    // Motion resets streak
    assert_eq!(
        tracker.observe(unstable, &config),
        Err(ScaleError::UnstableReading { state: "MOTION" })
    );
    assert_eq!(tracker.current_streak(), 0);

    assert_eq!(tracker.observe(s1, &config), Ok(None));
    assert_eq!(tracker.observe(s1, &config), Ok(None));
    let settled = tracker.observe(s1, &config).unwrap().unwrap();
    assert_eq!(settled.net_mg, 500_000);
}

#[test]
fn scale_adapter_surfaces_disconnection_explicitly() {
    let config = ScaleNormalizationConfig::default();
    let mut scale = SyntheticScale::new(Err(TransportError::disconnected(
        "scale-sim-01",
        "read_raw",
        "serial port closed",
    )));

    let err = scale.read_normalized(&config).unwrap_err();
    assert!(matches!(err, ScaleError::Transport(t) if t.is_disconnection()));
    assert_eq!(scale.connection_state(), ConnectionState::Disconnected);
}
