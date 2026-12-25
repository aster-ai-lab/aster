//! Per-backend gate that lets a catalog read batch wait for workspace tool IO.
//!
//! Depth counts in-flight tool reads. The reconciler waits before a batch that
//! will call `read_catalog_candidate`. An in-flight batch is not cancelled.
//! `notified()` is created before the depth recheck. Tokio registers that
//! waiter only when the future is polled, so the transition to zero uses
//! `notify_one`, which stores a permit if the waiter is not registered yet.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use tokio::sync::Notify;

#[derive(Clone)]
pub(crate) struct ToolIoGate {
    inner: Arc<ToolIoInner>,
}

struct ToolIoInner {
    depth: AtomicUsize,
    notify: Notify,
}

pub(crate) struct ToolIoGuard {
    inner: Option<Arc<ToolIoInner>>,
}

impl ToolIoGate {
    pub(crate) fn new() -> Self {
        Self {
            inner: Arc::new(ToolIoInner {
                depth: AtomicUsize::new(0),
                notify: Notify::new(),
            }),
        }
    }

    /// Guard that does not change depth. Used when no manifest backend is attached.
    pub(crate) fn idle_guard() -> ToolIoGuard {
        ToolIoGuard { inner: None }
    }

    pub(crate) fn enter(&self) -> ToolIoGuard {
        self.inner.depth.fetch_add(1, Ordering::AcqRel);
        ToolIoGuard {
            inner: Some(Arc::clone(&self.inner)),
        }
    }

    pub(crate) async fn wait_until_idle(&self) {
        loop {
            let notified = self.inner.notify.notified();
            if self.inner.depth.load(Ordering::Acquire) == 0 {
                return;
            }
            notified.await;
        }
    }
}

impl Drop for ToolIoGuard {
    fn drop(&mut self) {
        let Some(inner) = self.inner.take() else {
            return;
        };
        if inner.depth.fetch_sub(1, Ordering::AcqRel) == 1 {
            inner.notify.notify_one();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;
    use std::time::Duration;

    #[tokio::test]
    async fn held_gate_blocks_until_the_last_guard_drops() {
        let gate = ToolIoGate::new();
        let outer = gate.enter();
        let inner = gate.enter();
        drop(inner);
        let waiting = gate.clone();
        let finished = Arc::new(AtomicBool::new(false));
        let finished_task = Arc::clone(&finished);
        let task = tokio::spawn(async move {
            waiting.wait_until_idle().await;
            finished_task.store(true, Ordering::Release);
        });
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(
            !finished.load(Ordering::Acquire),
            "catalog batch proceeded while a tool read was held"
        );
        drop(outer);
        tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .expect("tool io release timed out")
            .expect("waiter task");
    }

    #[tokio::test]
    async fn release_before_the_waiter_is_polled_does_not_stick() {
        let gate = ToolIoGate::new();
        for _ in 0..32 {
            let guard = gate.enter();
            let waiting = gate.clone();
            let task = tokio::spawn(async move { waiting.wait_until_idle().await });
            drop(guard);
            tokio::time::timeout(Duration::from_secs(2), task)
                .await
                .expect("lost wakeup")
                .expect("waiter task");
        }
    }

    #[tokio::test]
    async fn idle_guard_does_not_block() {
        let gate = ToolIoGate::new();
        let _idle = ToolIoGate::idle_guard();
        tokio::time::timeout(Duration::from_secs(1), gate.wait_until_idle())
            .await
            .expect("idle gate blocked");
    }
}
