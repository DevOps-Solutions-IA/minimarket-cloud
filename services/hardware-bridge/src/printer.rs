use core::fmt;
use std::collections::HashMap;

use crate::contracts::{sha256, ConnectionState, DeviceInfo, PrinterCapabilities};
use crate::error::{PrinterError, TransportError};

/// Validated non-empty identifier for a print job.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct PrintJobId(String);

impl PrintJobId {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for PrintJobId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Validated idempotency key preventing silent duplicate print jobs.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct IdempotencyKey(String);

impl IdempotencyKey {
    pub fn new(raw: impl Into<String>) -> Result<Self, PrinterError> {
        let s = raw.into();
        if s.is_empty() || s.len() > 128 {
            return Err(PrinterError::InvalidIdempotencyKey {
                reason: "key length must be between 1 and 128 bytes".to_string(),
            });
        }
        if !s.bytes().all(|b| b.is_ascii_graphic()) {
            return Err(PrinterError::InvalidIdempotencyKey {
                reason: "key must contain only printable non-whitespace ASCII characters"
                    .to_string(),
            });
        }
        Ok(Self(s))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for IdempotencyKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Text alignment for abstract receipt/label lines.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LineAlignment {
    Left,
    Center,
    Right,
}

impl LineAlignment {
    fn tag(self) -> u8 {
        match self {
            Self::Left => 0,
            Self::Center => 1,
            Self::Right => 2,
        }
    }
}

/// Abstract, vendor-neutral line in a print document.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrintLine {
    pub text: String,
    pub alignment: LineAlignment,
    pub emphasis: bool,
}

impl PrintLine {
    pub fn left(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            alignment: LineAlignment::Left,
            emphasis: false,
        }
    }

    pub fn center_bold(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            alignment: LineAlignment::Center,
            emphasis: true,
        }
    }
}

/// Vendor-neutral print document payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrintDocument {
    pub lines: Vec<PrintLine>,
    pub cut_after_print: bool,
    pub open_cash_drawer: bool,
}

impl PrintDocument {
    pub fn validate(&self) -> Result<(), PrinterError> {
        if self.lines.is_empty() {
            return Err(PrinterError::EmptyDocument);
        }
        Ok(())
    }

    /// Deterministic canonical serialization used for payload digesting.
    pub fn canonical_bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.push(u8::from(self.cut_after_print));
        out.push(u8::from(self.open_cash_drawer));
        out.extend_from_slice(&(self.lines.len() as u64).to_be_bytes());
        for line in &self.lines {
            out.push(line.alignment.tag());
            out.push(u8::from(line.emphasis));
            let bytes = line.text.as_bytes();
            out.extend_from_slice(&(bytes.len() as u64).to_be_bytes());
            out.extend_from_slice(bytes);
        }
        out
    }

    pub fn payload_digest(&self) -> [u8; 32] {
        sha256(&self.canonical_bytes())
    }
}

/// Explicit acknowledgement returned by a printer adapter after dispatching a job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrintAck {
    pub ack_code: String,
}

/// Explicit lifecycle state of a print job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PrintJobState {
    Queued,
    Dispatching {
        attempt: u32,
    },
    Completed {
        attempt: u32,
        ack_code: String,
    },
    FailedRetryable {
        attempt: u32,
        reason: String,
        disconnected: bool,
    },
    FailedPermanent {
        attempt: u32,
        reason: String,
    },
    Cancelled,
}

impl PrintJobState {
    pub fn name(&self) -> &'static str {
        match self {
            Self::Queued => "QUEUED",
            Self::Dispatching { .. } => "DISPATCHING",
            Self::Completed { .. } => "COMPLETED",
            Self::FailedRetryable { .. } => "FAILED_RETRYABLE",
            Self::FailedPermanent { .. } => "FAILED_PERMANENT",
            Self::Cancelled => "CANCELLED",
        }
    }
}

/// Auditable print job record tracked by [`PrintSpooler`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrintJobRecord {
    pub job_id: PrintJobId,
    pub idempotency_key: IdempotencyKey,
    pub payload_digest: [u8; 32],
    pub document: PrintDocument,
    pub attempt: u32,
    pub max_attempts: u32,
    pub state: PrintJobState,
    pub reprint_of: Option<PrintJobId>,
}

/// Outcome of submitting a print job with an [`IdempotencyKey`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SubmitOutcome {
    Created(PrintJobRecord),
    DuplicateIdempotent(PrintJobRecord),
}

/// Vendor-neutral contract for printer adapters.
pub trait PrinterAdapter {
    fn device_info(&self) -> &DeviceInfo;
    fn capabilities(&self) -> PrinterCapabilities;
    fn connection_state(&self) -> ConnectionState;
    fn dispatch_document(
        &mut self,
        job_id: &PrintJobId,
        document: &PrintDocument,
    ) -> Result<PrintAck, TransportError>;
}

/// In-memory print job spooler enforcing idempotency, explicit state transitions,
/// and bounded retries without silent duplication.
#[derive(Debug, Default)]
pub struct PrintSpooler {
    next_seq: u64,
    jobs: HashMap<PrintJobId, PrintJobRecord>,
    by_idempotency_key: HashMap<IdempotencyKey, PrintJobId>,
}

impl PrintSpooler {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn get_job(&self, job_id: &PrintJobId) -> Option<&PrintJobRecord> {
        self.jobs.get(job_id)
    }

    pub fn get_by_idempotency_key(&self, key: &IdempotencyKey) -> Option<&PrintJobRecord> {
        self.by_idempotency_key
            .get(key)
            .and_then(|id| self.jobs.get(id))
    }

    pub fn job_count(&self) -> usize {
        self.jobs.len()
    }

    /// Submits a print job under `key`.
    ///
    /// - Same `key` + same `payload_digest`: returns `SubmitOutcome::DuplicateIdempotent` with the existing record.
    /// - Same `key` + different `payload_digest`: returns `Err(PrinterError::IdempotencyConflict)`.
    pub fn submit(
        &mut self,
        key: IdempotencyKey,
        document: PrintDocument,
        max_attempts: u32,
        reprint_of: Option<PrintJobId>,
    ) -> Result<SubmitOutcome, PrinterError> {
        document.validate()?;
        if max_attempts == 0 {
            return Err(PrinterError::InvalidConfig {
                detail: "max_attempts must be at least 1".to_string(),
            });
        }
        if let Some(orig_id) = &reprint_of {
            if !self.jobs.contains_key(orig_id) {
                return Err(PrinterError::JobNotFound {
                    job_id: orig_id.to_string(),
                });
            }
        }

        let digest = document.payload_digest();

        if let Some(existing_id) = self.by_idempotency_key.get(&key) {
            if let Some(existing) = self.jobs.get(existing_id) {
                if existing.payload_digest == digest {
                    return Ok(SubmitOutcome::DuplicateIdempotent(existing.clone()));
                }
                return Err(PrinterError::IdempotencyConflict {
                    key: key.to_string(),
                });
            }
        }

        self.next_seq = self.next_seq.saturating_add(1);
        let job_id = PrintJobId(format!("job-{:06}", self.next_seq));
        let record = PrintJobRecord {
            job_id: job_id.clone(),
            idempotency_key: key.clone(),
            payload_digest: digest,
            document,
            attempt: 0,
            max_attempts,
            state: PrintJobState::Queued,
            reprint_of,
        };

        self.by_idempotency_key.insert(key, job_id.clone());
        self.jobs.insert(job_id, record.clone());
        Ok(SubmitOutcome::Created(record))
    }

    /// Dispatches or retries a queued/retryable print job through `adapter`.
    pub fn dispatch(
        &mut self,
        job_id: &PrintJobId,
        adapter: &mut dyn PrinterAdapter,
    ) -> Result<PrintJobRecord, PrinterError> {
        let caps = adapter.capabilities();

        let (document, next_attempt) = {
            let job = self
                .jobs
                .get_mut(job_id)
                .ok_or_else(|| PrinterError::JobNotFound {
                    job_id: job_id.to_string(),
                })?;

            match &job.state {
                PrintJobState::Completed { .. } => {
                    return Err(PrinterError::AlreadyCompleted {
                        job_id: job_id.to_string(),
                    });
                }
                PrintJobState::Queued | PrintJobState::FailedRetryable { .. } => {}
                other => {
                    return Err(PrinterError::InvalidStateTransition {
                        job_id: job_id.to_string(),
                        from: other.name(),
                        to: "DISPATCHING",
                    });
                }
            }

            if job.attempt >= job.max_attempts {
                return Err(PrinterError::MaxRetriesExceeded {
                    job_id: job_id.to_string(),
                    max_attempts: job.max_attempts,
                });
            }

            if job.document.lines.len() > caps.max_lines_per_job {
                return Err(PrinterError::DocumentTooLarge {
                    max_lines: caps.max_lines_per_job,
                    actual_lines: job.document.lines.len(),
                });
            }
            if job.document.cut_after_print && !caps.supports_cut {
                return Err(PrinterError::UnsupportedCapability { capability: "cut" });
            }
            if job.document.open_cash_drawer && !caps.supports_cash_drawer {
                return Err(PrinterError::UnsupportedCapability {
                    capability: "cash_drawer",
                });
            }

            let next_attempt = job.attempt.saturating_add(1);
            job.attempt = next_attempt;
            job.state = PrintJobState::Dispatching {
                attempt: next_attempt,
            };
            (job.document.clone(), next_attempt)
        };

        let result = adapter.dispatch_document(job_id, &document);
        let job = self
            .jobs
            .get_mut(job_id)
            .ok_or_else(|| PrinterError::JobNotFound {
                job_id: job_id.to_string(),
            })?;

        match result {
            Ok(ack) => {
                job.state = PrintJobState::Completed {
                    attempt: next_attempt,
                    ack_code: ack.ack_code,
                };
                Ok(job.clone())
            }
            Err(err) => {
                let can_retry = (err.is_retryable() || err.is_disconnection())
                    && next_attempt < job.max_attempts;
                if can_retry {
                    job.state = PrintJobState::FailedRetryable {
                        attempt: next_attempt,
                        reason: err.to_string(),
                        disconnected: err.is_disconnection(),
                    };
                } else {
                    job.state = PrintJobState::FailedPermanent {
                        attempt: next_attempt,
                        reason: err.to_string(),
                    };
                }
                Err(PrinterError::Transport(err))
            }
        }
    }

    /// Cancels a job that is `Queued` or `FailedRetryable`.
    pub fn cancel(&mut self, job_id: &PrintJobId) -> Result<PrintJobRecord, PrinterError> {
        let job = self
            .jobs
            .get_mut(job_id)
            .ok_or_else(|| PrinterError::JobNotFound {
                job_id: job_id.to_string(),
            })?;

        match &job.state {
            PrintJobState::Queued | PrintJobState::FailedRetryable { .. } => {
                job.state = PrintJobState::Cancelled;
                Ok(job.clone())
            }
            other => Err(PrinterError::InvalidStateTransition {
                job_id: job_id.to_string(),
                from: other.name(),
                to: "CANCELLED",
            }),
        }
    }
}
