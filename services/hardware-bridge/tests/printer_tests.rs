use std::collections::VecDeque;

use hardware_bridge::{
    sha256, ConnectionState, DeviceId, DeviceInfo, DeviceKind, IdempotencyKey, PrintAck,
    PrintDocument, PrintJobId, PrintJobState, PrintLine, PrintSpooler, PrinterAdapter,
    PrinterCapabilities, PrinterError, SubmitOutcome, TransportError, TransportErrorKind,
    PROTOCOL_VERSION,
};

struct SyntheticPrinter {
    info: DeviceInfo,
    caps: PrinterCapabilities,
    state: ConnectionState,
    outcomes: VecDeque<Result<PrintAck, TransportError>>,
    dispatched_jobs: Vec<PrintJobId>,
}

impl SyntheticPrinter {
    fn new(caps: PrinterCapabilities, outcomes: Vec<Result<PrintAck, TransportError>>) -> Self {
        Self {
            info: DeviceInfo {
                id: DeviceId::new("printer-sim-01").unwrap(),
                kind: DeviceKind::Printer,
                label: "Synthetic Thermal Printer".to_string(),
                protocol_version: PROTOCOL_VERSION,
            },
            caps,
            state: ConnectionState::Ready,
            outcomes: outcomes.into(),
            dispatched_jobs: Vec::new(),
        }
    }
}

impl PrinterAdapter for SyntheticPrinter {
    fn device_info(&self) -> &DeviceInfo {
        &self.info
    }

    fn capabilities(&self) -> PrinterCapabilities {
        self.caps
    }

    fn connection_state(&self) -> ConnectionState {
        self.state
    }

    fn dispatch_document(
        &mut self,
        job_id: &PrintJobId,
        _document: &PrintDocument,
    ) -> Result<PrintAck, TransportError> {
        self.dispatched_jobs.push(job_id.clone());
        match self.outcomes.pop_front() {
            Some(Ok(ack)) => {
                self.state = ConnectionState::Ready;
                Ok(ack)
            }
            Some(Err(err)) => {
                if err.is_disconnection() {
                    self.state = ConnectionState::Disconnected;
                }
                Err(err)
            }
            None => Ok(PrintAck {
                ack_code: "ACK-DEFAULT".to_string(),
            }),
        }
    }
}

fn default_caps() -> PrinterCapabilities {
    PrinterCapabilities {
        max_columns: 42,
        max_lines_per_job: 100,
        supports_cut: true,
        supports_cash_drawer: false,
    }
}

fn sample_doc(total: &str) -> PrintDocument {
    PrintDocument {
        lines: vec![
            PrintLine::center_bold("MINIMARKET CLOUD"),
            PrintLine::left(format!("TOTAL: {total}")),
        ],
        cut_after_print: true,
        open_cash_drawer: false,
    }
}

#[test]
fn sha256_matches_standard_vector_and_idempotency_key_validates() {
    // NIST empty string vector: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
    let empty_digest = sha256(b"");
    assert_eq!(empty_digest[0], 0xe3);
    assert_eq!(empty_digest[1], 0xb0);
    assert_eq!(empty_digest[31], 0x55);

    assert!(IdempotencyKey::new("").is_err());
    assert!(IdempotencyKey::new("bad key").is_err());
    assert!(IdempotencyKey::new("a".repeat(129)).is_err());
    assert!(IdempotencyKey::new("sale-001:receipt:1").is_ok());
}

#[test]
fn idempotent_submit_prevents_silent_duplication_and_detects_conflicts() {
    let mut spooler = PrintSpooler::new();
    let key = IdempotencyKey::new("sale-100:receipt:1").unwrap();
    let doc = sample_doc("$10.000");

    let first = spooler.submit(key.clone(), doc.clone(), 3, None).unwrap();
    let job_id = match first {
        SubmitOutcome::Created(rec) => rec.job_id,
        SubmitOutcome::DuplicateIdempotent(_) => panic!("expected Created"),
    };

    // Replay with identical key and payload returns existing job without creating a second one
    let second = spooler.submit(key.clone(), doc, 3, None).unwrap();
    assert!(matches!(
        second,
        SubmitOutcome::DuplicateIdempotent(rec) if rec.job_id == job_id
    ));
    assert_eq!(spooler.job_count(), 1);

    // Replay with same key but different payload fails with IdempotencyConflict
    let conflict = spooler.submit(key, sample_doc("$99.000"), 3, None);
    assert_eq!(
        conflict,
        Err(PrinterError::IdempotencyConflict {
            key: "sale-100:receipt:1".to_string()
        })
    );
}

#[test]
fn retry_on_disconnect_succeeds_and_completed_job_cannot_be_reprinted_silently() {
    let mut spooler = PrintSpooler::new();
    let mut printer = SyntheticPrinter::new(
        default_caps(),
        vec![
            Err(TransportError::disconnected(
                "printer-sim-01",
                "dispatch_document",
                "USB printer disconnected",
            )),
            Ok(PrintAck {
                ack_code: "ACK-002".to_string(),
            }),
        ],
    );

    let key = IdempotencyKey::new("sale-200:receipt:1").unwrap();
    let SubmitOutcome::Created(created) =
        spooler.submit(key, sample_doc("$25.000"), 3, None).unwrap()
    else {
        panic!("expected Created");
    };

    // Attempt 1 fails with disconnection -> FailedRetryable
    let err1 = spooler.dispatch(&created.job_id, &mut printer).unwrap_err();
    assert!(matches!(err1, PrinterError::Transport(t) if t.is_disconnection()));
    let after_fail = spooler.get_job(&created.job_id).unwrap();
    assert!(matches!(
        after_fail.state,
        PrintJobState::FailedRetryable {
            attempt: 1,
            disconnected: true,
            ..
        }
    ));

    // Attempt 2 succeeds -> Completed
    let completed = spooler.dispatch(&created.job_id, &mut printer).unwrap();
    assert_eq!(
        completed.state,
        PrintJobState::Completed {
            attempt: 2,
            ack_code: "ACK-002".to_string()
        }
    );

    // Re-dispatching completed job must fail (no silent duplicate print)
    let dup_dispatch = spooler.dispatch(&created.job_id, &mut printer);
    assert_eq!(
        dup_dispatch,
        Err(PrinterError::AlreadyCompleted {
            job_id: created.job_id.to_string()
        })
    );
    assert_eq!(printer.dispatched_jobs.len(), 2);

    // Explicit reprint uses a new idempotency key and links original job
    let reprint_key = IdempotencyKey::new("sale-200:reprint:1").unwrap();
    let SubmitOutcome::Created(reprint) = spooler
        .submit(
            reprint_key,
            sample_doc("$25.000"),
            2,
            Some(created.job_id.clone()),
        )
        .unwrap()
    else {
        panic!("expected Created");
    };
    assert_eq!(reprint.reprint_of, Some(created.job_id));
}

#[test]
fn permanent_failure_max_retries_capability_and_cancel_enforced() {
    let mut spooler = PrintSpooler::new();
    let mut printer = SyntheticPrinter::new(
        default_caps(),
        vec![
            Err(TransportError::timeout(
                Some("printer-sim-01".to_string()),
                "dispatch_document",
                "paper jam timeout",
            )),
            Err(TransportError::timeout(
                Some("printer-sim-01".to_string()),
                "dispatch_document",
                "paper jam timeout",
            )),
            Err(TransportError::new(
                TransportErrorKind::PermissionDenied,
                Some("printer-sim-01".to_string()),
                "dispatch_document",
                "device permission denied",
            )),
        ],
    );

    // Max attempts = 2
    let key1 = IdempotencyKey::new("job-max-retries").unwrap();
    let SubmitOutcome::Created(job1) = spooler.submit(key1, sample_doc("$5.000"), 2, None).unwrap()
    else {
        panic!("expected Created");
    };
    assert!(spooler.dispatch(&job1.job_id, &mut printer).is_err());
    assert!(spooler.dispatch(&job1.job_id, &mut printer).is_err());
    assert!(matches!(
        spooler.get_job(&job1.job_id).unwrap().state,
        PrintJobState::FailedPermanent { attempt: 2, .. }
    ));
    assert!(matches!(
        spooler.dispatch(&job1.job_id, &mut printer),
        Err(PrinterError::InvalidStateTransition { .. })
    ));

    // Non-retryable PermissionDenied immediately becomes FailedPermanent
    let key2 = IdempotencyKey::new("job-perm-denied").unwrap();
    let SubmitOutcome::Created(job2) = spooler.submit(key2, sample_doc("$6.000"), 3, None).unwrap()
    else {
        panic!("expected Created");
    };
    assert!(spooler.dispatch(&job2.job_id, &mut printer).is_err());
    assert!(matches!(
        spooler.get_job(&job2.job_id).unwrap().state,
        PrintJobState::FailedPermanent { attempt: 1, .. }
    ));

    // Unsupported capability (cash drawer) rejected before dispatching
    let mut drawer_doc = sample_doc("$7.000");
    drawer_doc.open_cash_drawer = true;
    let key3 = IdempotencyKey::new("job-drawer").unwrap();
    let SubmitOutcome::Created(job3) = spooler.submit(key3, drawer_doc, 2, None).unwrap() else {
        panic!("expected Created");
    };
    assert_eq!(
        spooler.dispatch(&job3.job_id, &mut printer),
        Err(PrinterError::UnsupportedCapability {
            capability: "cash_drawer"
        })
    );
    assert_eq!(spooler.get_job(&job3.job_id).unwrap().attempt, 0);

    // Cancel queued job
    let cancelled = spooler.cancel(&job3.job_id).unwrap();
    assert_eq!(cancelled.state, PrintJobState::Cancelled);
    assert!(matches!(
        spooler.cancel(&job3.job_id),
        Err(PrinterError::InvalidStateTransition { .. })
    ));
}
