val path_of_target : string -> string
val client_ip : string -> string

val should_prune_rate_state :
  last_pruned_window:int -> now:int -> entry_count:int -> max_entries:int -> bool

val should_fallback_to_jwt :
  has_x_api_key:bool -> has_bearer:bool -> invalid_code:string -> bool
