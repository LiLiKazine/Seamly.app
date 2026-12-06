use futures_channel::oneshot;
use std::sync::{OnceLock, mpsc};
use std::thread;

type Job = Box<dyn FnOnce() + Send>;

/// One named FIFO thread, started on first use. Each kind of work owns its own `static`
/// worker, so a long job of one kind never queues another kind behind it.
pub(crate) struct Worker {
    name: &'static str,
    queue: OnceLock<Result<mpsc::Sender<Job>, std::io::Error>>,
}

/// The job did not produce a value: the thread could not start, or the job panicked.
#[derive(Debug)]
pub(crate) struct WorkerUnavailable;

impl Worker {
    pub(crate) const fn new(name: &'static str) -> Self {
        Self {
            name,
            queue: OnceLock::new(),
        }
    }

    /// Runs `job` on this worker's thread after every job queued before it. A job whose
    /// caller dropped the returned future before it started is skipped.
    pub(crate) async fn run<T: Send + 'static>(
        &'static self,
        job: impl FnOnce() -> T + Send + 'static,
    ) -> Result<T, WorkerUnavailable> {
        let queue = self
            .queue
            .get_or_init(|| {
                let (sender, receiver) = mpsc::channel::<Job>();
                thread::Builder::new()
                    .name(self.name.into())
                    .spawn(move || {
                        for job in receiver {
                            // A panicking job drops its reply, which its caller sees as
                            // `WorkerUnavailable`. Keep the thread available for later jobs.
                            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(job));
                        }
                    })?;
                Ok(sender)
            })
            .as_ref()
            .map_err(|_| WorkerUnavailable)?;
        let (reply, result) = oneshot::channel();
        queue
            .send(Box::new(move || {
                if reply.is_canceled() {
                    return;
                }
                // The caller may leave while the job runs; its value then has no reader.
                let _ = reply.send(job());
            }))
            .map_err(|_| WorkerUnavailable)?;
        result.await.map_err(|_| WorkerUnavailable)
    }
}
