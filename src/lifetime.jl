# `Base.@nospecializeinfer` (Julia 1.10+) keeps inference from specializing on arguments
# marked `@nospecialize`; on older versions those arguments are only kept out of codegen.
macro nospecializeinfer(ex)
    isdefined(Base, Symbol("@nospecializeinfer")) || return esc(ex)
    return esc(:(Base.@nospecializeinfer $ex))
end

"""
    ObservableLifetime(; lock = ReentrantLock())

Owns observer functions. `on`, `onany`, `map!` and `map` called with a lifetime after
the callback register the listeners they create with it:

```julia
lifetime = ObservableLifetime()
on(x -> println(x), lifetime, obs)
label = map(x -> "value: \$x", lifetime, obs)
close(lifetime)    # removes both listeners
```

`close(lifetime)` removes all listeners and prevents new ones from being attached.
`empty!(lifetime)` removes all listeners and stays open for an owner whose content is rebuilt.

An owner (a scene, a session, a widget, …) holds a lifetime, overloads
[`Observables.lifetime`](@ref) to return it, and forwards `on(f, owner, obs)` and friends
with [`@lifetime_owner`](@ref). Pass the owner's `ReentrantLock` as `lock` to share
it with the lifetime. Lifetimes that register on the same observable concurrently
can share this lock to serialize insertion and cleanup.

The callback and the observables are not specialized on: one compiled method serves every
callback, which keeps compile time flat in code with many distinct closures.
"""
mutable struct ObservableLifetime
    listeners::Vector{ObserverFunction}
    lock::ReentrantLock
    closed::Bool
end

ObservableLifetime(; lock::ReentrantLock = ReentrantLock()) =
    ObservableLifetime(ObserverFunction[], lock, false)

"""
    lifetime(owner) -> ObservableLifetime

The lifetime that owns the listeners registered with `owner`. Owner types overload this
and forward the listener functions with [`@lifetime_owner`](@ref).
"""
lifetime(lt::ObservableLifetime) = lt

Base.isopen(lt::ObservableLifetime) = lock(() -> !lt.closed, lt.lock)

Base.show(io::IO, lt::ObservableLifetime) =
    print(io, "ObservableLifetime(", length(lt.listeners), " listeners", lt.closed ? ", closed)" : ")")

"""
    push!(lifetime::ObservableLifetime, obsfunc::ObserverFunction)

Keep the listener `obsfunc` until `lifetime` ends, or remove it right away if it already
has. For listeners created with plain `on`; `on(f, lifetime, obs)` does this itself.
"""
function Base.push!(lt::ObservableLifetime, obsfunc::ObserverFunction)
    lock(lt.lock) do
        lt.closed ? off(obsfunc) : push!(lt.listeners, obsfunc)
    end
    return lt
end

"""
    append!(lifetime::ObservableLifetime, obsfuncs)

[`push!`](@ref) each listener in `obsfuncs`.
"""
function Base.append!(lt::ObservableLifetime, obsfuncs)
    for obsfunc in obsfuncs
        push!(lt, obsfunc::ObserverFunction)
    end
    return lt
end

"""
    to_observable(x)

The observable that a lifetime-owned listener subscribes to for argument `x`: `x` itself
for an `AbstractObservable`, and for any other value, which is passed to the callback
as-is. Packages overload it for their observable-like types.
"""
to_observable(@nospecialize(x)) = x

"Remove every listener of `lt`; `close` marks it closed as well."
function release!(lt::ObservableLifetime, close::Bool)
    lock(lt.lock) do
        close && (lt.closed = true)
        foreach(off, lt.listeners)
        empty!(lt.listeners)
    end
    return lt
end

"""
    close(lifetime::ObservableLifetime)

Remove all listeners of `lifetime` and prevent new ones from being attached.
"""
Base.close(lt::ObservableLifetime) = (release!(lt, true); nothing)

"""
    empty!(lifetime::ObservableLifetime)

Remove all listeners of `lifetime`; it stays open for new ones.
"""
Base.empty!(lt::ObservableLifetime) = release!(lt, false)

# Register and record the same listener under the owner lock. Run hooks after
# releasing it, as they can call back into the owner or other observables.
@nospecializeinfer function register_lifetime_listener(@nospecialize(f), lt::ObservableLifetime,
                                                      @nospecialize(observable::AbstractObservable), priority::Int)
    obsfunc = ObserverFunction(f, observable, false)
    Base.@lock lt.lock begin
        lt.closed && return obsfunc
        register_callback(observable, priority, f)
        push!(lt.listeners, obsfunc)
    end
    notify_add_handlers(f, observable)
    return obsfunc
end

"""
    on(f, owner, observable; priority = 0, update = false) -> ObserverFunction

[`on`](@ref) with the listener owned by `owner`'s [`lifetime`](@ref).
"""
@nospecializeinfer function on(@nospecialize(f), lt::ObservableLifetime, @nospecialize(x);
                               priority::Int = 0, update::Bool = false)
    observable = to_observable(x)::AbstractObservable
    obsfunc = register_lifetime_listener(f, lt, observable, priority)
    update && f(observable[])
    return obsfunc
end

# Resolve the default conversion without specializing on the callback or Observable eltype.
@nospecializeinfer function on(@nospecialize(f), lt::ObservableLifetime, @nospecialize(x::Observable);
                               priority::Int = 0, update::Bool = false)
    observable = to_observable(x)::AbstractObservable
    obsfunc = register_lifetime_listener(f, lt, observable, priority)
    update && f(observable[])
    return obsfunc
end

"""
    onany(f, owner, args...; priority = 0, update = false) -> Vector{ObserverFunction}

[`onany`](@ref) with the listeners owned by `owner`'s [`lifetime`](@ref).
"""
@nospecializeinfer function onany(@nospecialize(f), lt::ObservableLifetime, @nospecialize(args...);
                                  priority::Int = 0, update::Bool = false)
    args = map(to_observable, args)
    callback = OnAny(f, args)
    obsfuncs = ObserverFunction[]
    for observable in args
        observable isa AbstractObservable || continue
        push!(obsfuncs, register_lifetime_listener(callback, lt, observable, priority))
    end
    update && callback(nothing)
    return obsfuncs
end

"""
    map!(f, owner, result::AbstractObservable, args...; update = true, priority = 0) -> result

[`map!`](@ref) with the listeners owned by `owner`'s [`lifetime`](@ref).
"""
@nospecializeinfer function Base.map!(@nospecialize(f), lt::ObservableLifetime, @nospecialize(result::AbstractObservable),
                                      @nospecialize(args...); update::Bool = true, priority::Int = 0)
    args = map(to_observable, args)
    callback = MapCallback(f, result, args)
    for observable in args
        observable isa AbstractObservable || continue
        register_lifetime_listener(callback, lt, observable, priority)
    end
    update && callback(nothing)
    return result
end

"""
    map(f, owner, arg1, args...; ignore_equal_values = false, priority = 0) -> Observable

[`map`](@ref) with the listeners owned by `owner`'s [`lifetime`](@ref). The result's
element type is the type of the first value; unlike `map(f, arg1, args...)` it is not
inferred, so one compiled method serves every callback.
"""
@nospecializeinfer function Base.map(@nospecialize(f), lt::ObservableLifetime, @nospecialize(arg1),
                                     @nospecialize(args...); ignore_equal_values::Bool = false, priority::Int = 0)
    arg1 = to_observable(arg1)::AbstractObservable
    args = map(to_observable, args)
    result = Observable(f(arg1[], map(to_value, args)...); ignore_equal_values = ignore_equal_values)
    map!(f, lt, result, arg1, args...; update = false, priority = priority)
    return result
end

"""
    @lifetime_owner T

Forward `on`, `onany`, `map!` and `map` with an owner of type `T` after the callback to
the [`ObservableLifetime`](@ref) returned by `Observables.lifetime(owner::T)`:

```julia
struct Panel
    lifetime::ObservableLifetime
end
Observables.lifetime(p::Panel) = p.lifetime
Observables.@lifetime_owner Panel

on(x -> println(x), panel, obs)    # removed by close(panel.lifetime)
```

Observable arguments go through [`Observables.to_observable`](@ref), so packages can make
their own observable-like types usable with any owner.
"""
macro lifetime_owner(T)
    O = Observables
    # Escaped as a whole: the generated methods only use their own arguments and
    # module-qualified names, and nested macros must see the same argument names
    return esc(quote
        $O.@nospecializeinfer function $O.on(@nospecialize(f), owner::$T, @nospecialize(observable); kw...)
            return $O.on(f, $O.lifetime(owner), observable; kw...)
        end
        $O.@nospecializeinfer function $O.onany(@nospecialize(f), owner::$T, @nospecialize(args...); kw...)
            return $O.onany(f, $O.lifetime(owner), args...; kw...)
        end
        $O.@nospecializeinfer function Base.map!(@nospecialize(f), owner::$T, @nospecialize(result::$O.AbstractObservable), @nospecialize(args...); kw...)
            return Base.map!(f, $O.lifetime(owner), result, args...; kw...)
        end
        $O.@nospecializeinfer function Base.map(@nospecialize(f), owner::$T, @nospecialize(arg1), @nospecialize(args...); kw...)
            return Base.map(f, $O.lifetime(owner), arg1, args...; kw...)
        end
        nothing
    end)
end
