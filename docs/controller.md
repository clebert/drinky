# Controller startup

`Controller.create` returns a handle for commands and queries on success. The controller borrows
host data from the start of `Controller.create` until `Controller.destroy` returns. If creation
fails, the borrow ends when `Controller.create` returns.

## Host data

Keep these inputs in `application.Options` alive and unchanged throughout the borrow:

- The buffers for `directories.working_directory` and `directories.home`. A new conversation uses
  both paths again.
- The `environment` map. The browser launcher uses it during sign-in.
- For a session, the environment block in `environ`. A run builds its own block from `environment`.

Keep the allocator, I/O implementation and `frontend.context_warning` callback valid throughout the
borrow. Keep the state and function tables for `sink`, `mailbox`, `transport`, `browser` and
`loopback` valid for the same period. The controller copies `frontend.instructions` and
`frontend.reference` during creation. The host can release those two buffers when
`Controller.create` returns.

## Refusal and cleanup

A refused run sends one `startup_refused` event to the sink. Copy the refusal in the callback if the
host needs it later. The controller releases its resources and returns `error.StartupRefused`
without a handle.

The host owns its mailbox. Close it before `Controller.destroy` or after a failed
`Controller.create`. Release any remaining mail with the controller allocator before you release the
allocator.
