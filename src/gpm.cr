require "socket"

class GPM
  VERSION = "2.1.1"

  USE_MAGIC = false
  MAGIC     = 0x47706D4Cu32
  SOCKET    = "/dev/gpmctl"

  # GPM writes its raw C structs onto the socket, so all multi-byte fields
  # are in the host's native byte order (little-endian on x86/most ARM).
  ENDIAN = IO::ByteFormat::SystemEndian

  @[Flags]
  enum Buttons
    RIGHT  =  1
    MIDDLE =  2
    LEFT   =  4
    FOURTH =  8
    UP     = 16
    DOWN   = 32
  end

  @[Flags]
  enum Modifiers
    SHIFT   = 1
    ALTGR   = 2
    CONTROL = 4
    META    = 8
  end

  enum Request
    SNAPSHOT = 0
    BUTTONS  = 1
    CONFIG   = 2
    NOPASTE  = 3
  end

  @[Flags]
  enum Margins
    TOP    = 1
    BOTTOM = 2
    LEFT   = 4
    RIGHT  = 8
  end

  @[Flags]
  enum Types
    MOVE = 1
    DRAG = 2 # exactly one of the bare ones is active at a time
    DOWN = 4
    UP   = 8

    SINGLE = 16 # at most one in three is set
    DOUBLE = 32
    TRIPLE = 64 # WARNING: I depend on the values

    MOTION = 128 # motion during click?
    HARD   = 256 # if set in the defaultMask, force an already used event to pass over to another handler

    ENTER =  512 # enter event, user in Roi's
    LEAVE = 1024 # leave event, used in Roi's

    # The "bare" (non-modifier) event bits: GPM_BARE_EVENTS in gpm.h.
    def bare_events
      self & (MOVE | DRAG | DOWN | UP | ENTER | LEAVE)
    end

    def strict_single?
      single? && !motion?
    end

    def any_single?
      single?
    end

    def strict_double?
      double? && !motion?
    end

    def any_double?
      double?
    end

    def strict_triple?
      triple? && !motion?
    end

    def any_triple?
      triple?
    end
  end

  record Config,
    event_mask : Types = Types::All, # 2047 (all defined Types bits)
    default_mask : Types = (Types::MOVE | Types::HARD),
    min_mod : UInt16 = 0,
    max_mod : UInt16 = 0xffff,
    pid : Int32 = Process.pid.to_i32,
    # TODO: for vc: should also check for /dev/input/ (if tty not found? And anyway, how?)
    #
    # Note that `record` evaluates this default eagerly on every `Config.new`,
    # even when `vc:` is passed explicitly, so `current_vc` must never raise.
    vc : Int32 = Config.current_vc

  struct Config
    # Number of the virtual console the process is running on, or 0 if it
    # can't be determined (stdio redirected, running under X/ssh, non-Linux).
    #
    # Like libgpm's `Gpm_Open`, checks stdin, stdout and stderr in that order
    # and recognizes both `/dev/ttyN` and `/dev/vc/N` names. Unlike it, a tty
    # that isn't a virtual console (e.g. a pty) is skipped, not misparsed.
    # The link is resolved through `/proc` because Crystal has no `ttyname`.
    def self.current_vc : Int32
      {0, 1, 2}.each do |fileno|
        name = File.readlink("/proc/self/fd/#{fileno}") rescue next
        if vc = name.match(%r{^/dev/(?:tty|vc/)(\d+)$}).try(&.[1].to_i)
          return vc
        end
      end
      0
    end
  end

  record Event,
    buttons : Buttons,
    modifiers : Modifiers,
    vc : UInt16, # virtual console
    dx : Int16,  # displacement x
    dy : Int16,  # displacement y for this event, and absolute x,y
    x : Int16,   # absolute x
    y : Int16,   # absolute y
    types : Types,
    clicks : Int32, # number of clicks, e.g. double click are determined by time-based processing
    margins : Margins,
    # wdx/y: wheel displacement for this event. No absolute value needed since
    # wheel movement is used for scrolling, not cursor positioning. A single
    # mouse uses wdy ("vertical scroll" wheel).
    wdx : Int16,
    wdy : Int16 do
    # Uniform accessors for common mouse-event queries, instead of unpacking
    # the raw `Buttons`/`Modifiers`/`Types` flag words directly.

    # Modifier keys held during the event.
    def shift? : Bool
      modifiers.shift?
    end

    def ctrl? : Bool
      modifiers.control?
    end

    def meta? : Bool
      modifiers.meta?
    end

    # Which physical button the event pertains to.
    def left? : Bool
      buttons.left?
    end

    def middle? : Bool
      buttons.middle?
    end

    def right? : Bool
      buttons.right?
    end

    # Vertical scroll-wheel motion. Most mouse drivers (e.g. imps2) report it
    # only through `wdy`, positive meaning up, with no button set. The ms3
    # driver, and daemons predating `wdy`, set the `UP`/`DOWN` button bits,
    # which GPM then also "releases"; that release is not another scroll step.
    def wheel_up? : Bool
      wdy > 0 || (buttons.up? && !types.up?)
    end

    def wheel_down? : Bool
      wdy < 0 || (buttons.down? && !types.up?)
    end

    def wheel? : Bool
      wheel_up? || wheel_down?
    end

    # Action classification, derived from the `Types` flags.
    def pressed? : Bool
      types.down?
    end

    def released? : Bool
      types.up?
    end

    # Pointer motion (a bare move, or a drag with a button held). GPM also
    # types wheel motion as `MOVE`/`DRAG`; that only counts as pointer motion
    # if the pointer was displaced as well.
    def moved? : Bool
      return false unless types.move? || types.drag?
      (wdx == 0 && wdy == 0) || dx != 0 || dy != 0
    end
  end

  property file : String
  property socket : UNIXSocket
  property? use_magic : Bool
  getter config : Config
  property magic : UInt32

  # Regular events that `request` read while looking for its reply, to be
  # handed out by `get_event` before it reads from the socket again.
  @pending = Deque(Event).new

  # Connects to GPM and sends `config` as the connection handshake, so event
  # masks, modifier bounds and the console can be chosen before the first
  # event is delivered.
  def initialize(@file = SOCKET, @use_magic = USE_MAGIC, @magic = MAGIC, @config = Config.new)
    @socket = UNIXSocket.new @file

    # If the handshake fails, the exception would propagate before the socket
    # is ever handed back, leaking the descriptor until GC finalizes it. Close
    # explicitly on the error path instead.
    begin
      send_config
    rescue ex
      @socket.close
      raise ex
    end
  end

  # Replaces the connection's config and pushes it to GPM: the daemon treats
  # a `Gpm_Connect` with a non-zero pid written on an open connection as the
  # new configuration for it.
  #
  # Changing `vc` this way has no effect: GPM assigns the connection to a
  # console when it is made. Open a new connection to use another console.
  def config=(@config : Config)
    send_config
  end

  def send_config(config = @config, socket = @socket)
    # Assemble the whole Gpm_Connect struct in memory and write it in one call.
    buffer = IO::Memory.new @use_magic ? 20 : 16

    buffer.write_bytes @magic, ENDIAN if @use_magic

    # Trailing numbers are each field's cumulative byte END-offset in the
    # default (no-magic) layout. A leading 4-byte magic prefix shifts all by +4.
    #
    # The masks are truncated with `to_u16!`, like the C struct assignment:
    # complemented flags (`~Types::MOVE`) are negative and `to_u16` would raise.
    buffer.write_bytes config.event_mask.value.to_u16!, ENDIAN   # u16 -> ends @ 2
    buffer.write_bytes config.default_mask.value.to_u16!, ENDIAN # u16 -> ends @ 4
    buffer.write_bytes config.min_mod, ENDIAN                    # u16 -> ends @ 6
    buffer.write_bytes config.max_mod, ENDIAN                    # u16 -> ends @ 8
    buffer.write_bytes config.pid, ENDIAN                        # i32 -> ends @ 12
    buffer.write_bytes config.vc, ENDIAN                         # i32 -> ends @ 16

    socket.write buffer.to_slice
  end

  # Issues a request to GPM. A request is the config struct written with
  # `pid` 0 and `vc` set to the request number.
  #
  # SNAPSHOT and BUTTONS are answered with an `Event`, which is returned.
  # For SNAPSHOT, `x`/`y` hold the pointer position, `dx`/`dy` the screen
  # size, `buttons`/`modifiers`/`clicks` the current state and `vc` the active
  # console; for both, `types` carries the number of mouse buttons (2 or 3)
  # rather than event flags. CONFIG and NOPASTE are not answered, so `nil` is
  # returned without reading from the socket.
  #
  # The reply shares the stream with regular events. In particular, GPM sends
  # the pointer position right after connecting if `event_mask` has `MOVE`.
  # Events that arrive ahead of the reply are kept for `get_event`.
  #
  # Returns `nil` if the connection closes before the reply. Do not call this
  # while another fiber is blocked in `get_event`: that fiber would compete
  # for the reply.
  def request(request : Request) : Event?
    send_config @config.copy_with(pid: 0, vc: request.value)
    case request
    in .snapshot?, .buttons? then read_reply
    in .config?, .nopaste?   then nil
    end
  end

  private def read_reply : Event?
    while event = read_event(@socket, allow_bare: true)
      return event if reply? event
      @pending << event
    end
  end

  # Replies have the bare number of mouse buttons, 2 or 3, as their type. No
  # regular event does: `DRAG` always comes with `MOTION` and a click bit, and
  # never together with `MOVE`.
  private def reply?(event : Event) : Bool
    event.types.value.in?(2, 3)
  end

  # Reads a naturally-aligned field of `type` out of `ptr` at `offset`. GPM
  # writes its `Gpm_Event` C struct host-native and aligned from offset 0, so
  # a typed-pointer read reproduces it on any platform while skipping the
  # bounds-checked sub-slicing a `bytes[off, n]` decode would incur.
  private macro read_field(ptr, offset, type)
    ({{ ptr }} + {{ offset }}).as({{ type }}*).value
  end

  # Reads one event from the socket. Returns `nil` once the connection is
  # closed (e.g. GPM exits), so callers can use `while e = gpm.get_event`.
  def get_event(raw = @socket)
    if raw.same?(@socket) && (event = @pending.shift?)
      return event
    end
    read_event raw
  end

  # Pulls the whole 28-byte Gpm_Event struct with one `read_fully` and decodes
  # fields from that stack buffer, instead of a buffered read per field.
  private def read_event(raw, allow_bare = false) : Event?
    # Int32[7] (28 bytes) forces 4-byte alignment so every multi-byte field
    # below is aligned. ENDIAN is SystemEndian, matching how GPM writes the
    # struct, so each typed-pointer read is equivalent to `ENDIAN.decode`.
    storage = uninitialized Int32[7]
    ptr = storage.to_unsafe.as(UInt8*)
    filled = 0

    # A daemon built with GPM_USE_MAGIC prefixes every event with the magic
    # word, exactly as it expects one before the connect struct. Replies to
    # requests are the exception: it writes those bare, so with `allow_bare` a
    # word that isn't the magic is taken as the start of the struct itself.
    if @use_magic
      raw.read_fully(Slice.new(ptr, 4))
      magic = read_field(ptr, 0, UInt32)
      if magic != @magic
        raise IO::Error.new "GPM protocol error: expected magic #{@magic.to_s(16)}, got #{magic.to_s(16)}" unless allow_bare
        filled = 4
      end
    end

    raw.read_fully(Slice.new(ptr + filled, 28 - filled))

    Event.new(
      Buttons.new(ptr[0]),        # raw[0]
      Modifiers.new(ptr[1]),      # raw[1]
      read_field(ptr, 2, UInt16), # vc
      read_field(ptr, 4, Int16),  # dx
      read_field(ptr, 6, Int16),  # dy
      read_field(ptr, 8, Int16),  # x
      read_field(ptr, 10, Int16), # y
      Types.new(read_field(ptr, 12, Int32)),
      read_field(ptr, 16, Int32), # nr. of clicks
      Margins.new(read_field(ptr, 20, Int32)),
      read_field(ptr, 24, Int16), # wdx
      read_field(ptr, 26, Int16), # wdy
    )
  rescue IO::EOFError
    # GPM exited / closed its end: clean stream end, signalled as nil.
    nil
  rescue ex : IO::Error
    # Our own socket closed (e.g. via `stop` from another fiber while this
    # read was blocked) counts as "connection closed" too. Other I/O errors
    # are genuine failures and must still propagate.
    raise ex unless raw.closed?
    nil
  end

  def stop
    # Idempotent: calling stop twice is harmless.
    @pending.clear
    @socket.close
  end
end
