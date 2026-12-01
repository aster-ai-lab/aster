//! Hold on the first catalog reconcile.
//!
//! A released gate returns immediately. A held gate waits until its hold is
//! released or the catalog runtime is cancelled. Dropping the hold releases it,
//! so a session that never reaches its explicit release still indexes.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
pub(crate) struct CatalogReconcileGate {
    inner: Arc<GateInner>,
}

struct GateInner {
    released: AtomicBool,
    notify: Notify,
}

pub(crate) struct CatalogReconcileHold {
    inner: Arc<GateInner>,
    armed: AtomicBool,
}

impl CatalogReconcileGate {
    pub(crate) fn released() -> Self {
        Self {
            inner: Arc::new(GateInner {
                released: AtomicBool::new(true),
                notify: Notify::new(),
            }),
        }
    }

    /// Arm this gate. The returned hold is the only releaser besides its Drop.
    pub(crate) fn arm(&self) -> CatalogReconcileHold {
        self.inner.released.store(false, Ordering::Release);
        CatalogReconcileHold {
            inner: Arc::clone(&self.inner),
            armed: AtomicBool::new(true),
        }
    }

    pub(crate) async fn wait(&self, lifetime: &CancellationToken) {
        loop {
            if self.inner.released.load(Ordering::Acquire) || lifetime.is_cancelled() {
                return;
            }
            tokio::select! {
                _ = self.inner.notify.notified() => {}
                _ = lifetime.cancelled() => return,
            }
        }
    }
}

impl CatalogReconcileHold {
    pub(crate) fn release(&self) {
        if self.armed.swap(false, Ordering::AcqRel) {
            self.inner.released.store(true, Ordering::Release);
            self.inner.notify.notify_waiters();
        }
    }
}

impl Drop for CatalogReconcileHold {
    fn drop(&mut self) {
        self.release();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[tokio::test]
    async fn held_gate_does_not_pass_until_release() {
        let gate = CatalogReconcileGate::released();
        let hold = gate.arm();
        let waiting = gate.clone();
        let (entered_tx, entered_rx) = tokio::sync::oneshot::channel();
        let finished = Arc::new(AtomicBool::new(false));
        let finished_task = Arc::clone(&finished);
        tokio::spawn(async move {
            let _ = entered_tx.send(());
            let lifetime = CancellationToken::new();
            waiting.wait(&lifetime).await;
            finished_task.store(true, Ordering::Release);
        });
        entered_rx.await.expect("waiter entered");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(
            !finished.load(Ordering::Acquire),
            "reconcile gate passed while still held"
        );
        hold.release();
        tokio::time::timeout(Duration::from_secs(2), async {
            while !finished.load(Ordering::Acquire) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("release must unblock the catalog reconcile");
    }

    #[tokio::test]
    async fn dropping_the_hold_releases_the_gate() {
        let gate = CatalogReconcileGate::released();
        let hold = gate.arm();
        let waiting = gate.clone();
        let task = tokio::spawn(async move {
            let lifetime = CancellationToken::new();
            waiting.wait(&lifetime).await;
        });
        drop(hold);
        tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .expect("drop release timed out")
            .expect("waiter task");
    }

    #[tokio::test]
    async fn cancellation_unblocks_a_held_gate() {
        let gate = CatalogReconcileGate::released();
        let _hold = gate.arm();
        let waiting = gate.clone();
        let lifetime = CancellationToken::new();
        let cancel = lifetime.clone();
        let task = tokio::spawn(async move { waiting.wait(&cancel).await });
        lifetime.cancel();
        tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .expect("cancel timed out")
            .expect("waiter task");
    }
}
