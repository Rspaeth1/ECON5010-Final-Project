# Canonical physical inventories form a non-Cartesian mesh concentrated in hedge-adaptive coordinates.
struct ArbitrageurInventoryMesh
    ticks::Vector{NTuple{2,Int}}
    points::Vector{NTuple{2,Float64}}
    triangles::Vector{NTuple{3,Int}}
    exact::Dict{NTuple{2,Int},Int}
    limits::NTuple{2,Int}
    quantity_tick::Float64
end
@inline triangle_orientation(a,b,c)=(b[1]-a[1])*(c[2]-a[2])-(b[2]-a[2])*(c[1]-a[1])

# Incremental Delaunay construction uses only local numerical vertices, with an enclosing supertriangle.
function arbitrageur_triangulation(points::Vector{NTuple{2,Float64}})
    n=length(points);vertices=[points;[(-16.0,-16.0),(16.0,-16.0),(0.0,16.0)]]
    triangles=NTuple{3,Int}[(n+1,n+2,n+3)]
    for index in 1:n
        p=vertices[index];bad=Int[];edges=Dict{Tuple{Int,Int},Int}()
        for (i,t) in enumerate(triangles)
            a,b,c=(vertices[j] for j in t)
            ax,ay=a[1]-p[1],a[2]-p[2];bx,by=b[1]-p[1],b[2]-p[2];cx,cy=c[1]-p[1],c[2]-p[2]
            determinant=(ax^2+ay^2)*(bx*cy-by*cx)-(bx^2+by^2)*(ax*cy-ay*cx)+(cx^2+cy^2)*(ax*by-ay*bx)
            if determinant>1e-13
                push!(bad,i)
                for edge in ((t[1],t[2]),(t[2],t[3]),(t[3],t[1]))
                    key=minmax(edge...);edges[key]=get(edges,key,0)+1
                end
            end
        end
        isempty(bad) && error("inventory triangulation could not insert a vertex")
        deleteat!(triangles,bad)
        for (edge,count) in edges
            count==1 || continue
            a,b=edge;orientation=triangle_orientation(vertices[a],vertices[b],p)
            abs(orientation)>1e-13 || continue
            push!(triangles,orientation>0 ? (a,b,index) : (b,a,index))
        end
    end
    filter!(t->all(<=(n),t),triangles)
    area=sum(triangle_orientation(points[t[1]],points[t[2]],points[t[3]])/2 for t in triangles)
    abs(area-4.0)<1e-8 || error("inventory triangulation does not cover the full feasible rectangle: area=$area")
    return triangles
end

# The exact unequal-capacity r bounds are used before mapping back to physical quantity ticks.
function arbitrageur_inventory_mesh(environment::ArbitrageurExecutionEnvironment,spec::ArbitrageurSpec,current::NTuple{2,Int})
    qt=environment.quantity_tick;A=environment.maximum_exposure;h=environment.hedge_ratio
    C1=environment.limits[1]*qt*environment.marks[1]/A
    C2=environment.limits[2]*qt*environment.marks[2]/(h*A)
    maximum_m=(C1+C2)/2
    mlevels=maximum_m.*sinh.(range(-asinh(4.0),asinh(4.0);length=spec.utilization_nodes))./4
    append!(mlevels,(-1.0,0.0,1.0,(C1-C2)/2,(C2-C1)/2))
    unique!(sort!(mlevels))
    nodes=Set{NTuple{2,Int}}([(0,0),current])
    for q1 in (-environment.limits[1],environment.limits[1]),q2 in (-environment.limits[2],environment.limits[2])
        push!(nodes,(q1,q2))
    end
    for m in mlevels
        lower=max(-2(C1+m),2(m-C2));upper=min(2(C1-m),2(m+C2))
        lower<=upper+1e-12 || continue
        scale=max(qt*environment.marks[1]/A,qt*environment.marks[2]/(h*A))
        rs=lower==upper ? [lower] : scale.*sinh.(range(asinh(lower/scale),asinh(upper/scale);length=spec.imbalance_nodes))
        anchored=Set{Int}()
        for anchor in (0.0,-scale,scale)
            lower<=anchor<=upper || continue
            existing=findfirst(==(anchor),rs)
            if !isnothing(existing)
                push!(anchored,existing);continue
            end
            # Preserve earlier anchors; overwriting the zero or negative-fill knot biases the mesh.
            interior=[i for i in 2:length(rs)-1 if i ∉ anchored]
            isempty(interior) && continue
            index=interior[argmin(abs.(rs[interior].-anchor))]
            rs[index]=anchor;push!(anchored,index)
        end
        for r in rs
            alpha1=m+r/2;alpha2=m-r/2
            q1=clamp(round(Int,alpha1*A/(environment.marks[1]*qt)),-environment.limits[1],environment.limits[1])
            q2=clamp(round(Int,-h*alpha2*A/(environment.marks[2]*qt)),-environment.limits[2],environment.limits[2])
            push!(nodes,(q1,q2))
        end
    end
    for z in (-1.0,1.0)
        push!(nodes,arbitrageur_target(environment,z,1.0))
    end
    ticks=sort!(collect(nodes));points=[(q[1]/environment.limits[1],q[2]/environment.limits[2]) for q in ticks]
    return ArbitrageurInventoryMesh(ticks,points,arbitrageur_triangulation(points),Dict(q=>i for (i,q) in enumerate(ticks)),environment.limits,qt)
end

# Each workspace gets its own index. Bins retain triangulation order so a
# shared edge (including the tolerance band) selects the same first triangle.
const INVENTORY_WEIGHT_TOLERANCE=1e-11
struct ArbitrageurTriangleIndex
    bins::Matrix{Vector{NTuple{3,Int}}}
end

@inline function arbitrageur_bin(x::Float64,n::Int)
    return clamp(1+floor(Int,(clamp(x,-1.0,1.0)+1.0)*(n/2)),1,n)
end

function ArbitrageurTriangleIndex(mesh::ArbitrageurInventoryMesh)
    n=clamp(ceil(Int,sqrt(length(mesh.triangles)/2)),2,64)
    bins=[NTuple{3,Int}[] for _ in 1:n, _ in 1:n]
    for t in mesh.triangles
        a,b,c=(mesh.points[i] for i in t)
        area2=abs(triangle_orientation(a,b,c))
        # In [-1,1]^2 an orientation has absolute error below 64 eps.
        # Allow for two ratios, subtraction in w3, and the box width.
        # Unreliable bounds must never prune a possible first match.
        if area2>128*eps(Float64) && all(v->max(abs(v[1]),abs(v[2]))<=1.0,(a,b,c))
            pad=8*INVENTORY_WEIGHT_TOLERANCE+4096*eps(Float64)/area2
            ranges=ntuple(2) do i
                lo=prevfloat(min(a[i],b[i],c[i])-pad)
                hi=nextfloat(max(a[i],b[i],c[i])+pad)
                arbitrageur_bin(lo,n):arbitrageur_bin(hi,n)
            end
        else
            ranges=(1:n,1:n)
        end
        for j in ranges[2],i in ranges[1]
            push!(bins[i,j],t)
        end
    end
    return ArbitrageurTriangleIndex(bins)
end

# Barycentric weights preserve both inventory coordinates and reproduce affine functions exactly.
function arbitrageur_inventory_weights(mesh::ArbitrageurInventoryMesh,q::NTuple{2,Float64},
                                       index::Union{Nothing,ArbitrageurTriangleIndex}=nothing)
    key=(round(Int,q[1]),round(Int,q[2]))
    if q==(Float64(key[1]),Float64(key[2])) && haskey(mesh.exact,key)
        i=mesh.exact[key];return (i,i,i),(1.0,0.0,0.0)
    end
    p=(q[1]/mesh.limits[1],q[2]/mesh.limits[2])
    abs(p[1])<=1+1e-12 && abs(p[2])<=1+1e-12 || throw(ArgumentError("inventory interpolation outside physical feasibility"))
    if isnothing(index)
        candidates=mesh.triangles
    else
        n=size(index.bins,1)
        candidates=index.bins[arbitrageur_bin(p[1],n),arbitrageur_bin(p[2],n)]
    end
    for t in candidates
        a,b,c=(mesh.points[i] for i in t);denominator=triangle_orientation(a,b,c)
        w1=triangle_orientation(p,b,c)/denominator;w2=triangle_orientation(a,p,c)/denominator;w3=1-w1-w2
        if min(w1,w2,w3)>= -INVENTORY_WEIGHT_TOLERANCE
            weights=(max(0.0,w1),max(0.0,w2),max(0.0,w3));total=sum(weights)
            return t,ntuple(i->weights[i]/total,3)
        end
    end
    isnothing(index) || return arbitrageur_inventory_weights(mesh,q)
    error("physical inventory is not covered by the triangulation")
end
arbitrageur_inventory_weights(mesh::ArbitrageurInventoryMesh,q::NTuple{2,Int},
                              index::Union{Nothing,ArbitrageurTriangleIndex}=nothing)=
    arbitrageur_inventory_weights(mesh,(Float64(q[1]),Float64(q[2])),index)

# The predictive grid is signed; eta is removed only for an exactly zero momentum coefficient.
struct ArbitrageurGrid
    inventory::ArbitrageurInventoryMesh
    z::Vector{Float64}
    eta::Vector{Float64}
end
function arbitrageur_grid(environment::ArbitrageurExecutionEnvironment,model::ArbitrageurPredictiveModel,spec::ArbitrageurSpec,
                          current::NTuple{2,Int},z::Float64,eta::Float64;domain_multiplier::Float64=1.0)
    p=model.phi0+model.theta1;t=model.theta2
    variance=model.sigma^2*(1+t)/((1-t)*(1-p)*(1+p+2t))
    variance>0 && isfinite(variance) || throw(ArgumentError("invalid stable predictive stationary variance"))
    extent=domain_multiplier*max(spec.domain_standard_deviations*sqrt(variance),1.25abs(z),model.sigma)
    zgrid=extent.*sinh.(range(-asinh(4.0),asinh(4.0);length=spec.spread_nodes))./4
    zgrid[argmin(abs.(zgrid))]=0.0
    if t==0
        etagrid=[0.0]
    else
        eta_variance=2t^2*variance*(1-p)/(1+t)
        eta_extent=domain_multiplier*max(spec.domain_standard_deviations*sqrt(eta_variance),1.25abs(eta),abs(t)*model.sigma)
        eta_extent>0 || throw(ArgumentError("nonzero momentum dimension is numerically unrepresentable"))
        etagrid=collect(range(-eta_extent,eta_extent;length=spec.momentum_nodes));etagrid[argmin(abs.(etagrid))]=0.0
    end
    return ArbitrageurGrid(arbitrageur_inventory_mesh(environment,spec,current),zgrid,etagrid)
end

# Constant edge extension is an explicit numerical boundary approximation; every hit/overshoot is counted.
function arbitrageur_axis_bracket(grid::Vector{Float64},x::Float64)
    length(grid)==1 && return (1,0.0,x!=first(grid) ? abs(x-first(grid)) : 0.0)
    outside=max(first(grid)-x,x-last(grid),0.0)
    bounded=clamp(x,first(grid),last(grid));i=clamp(searchsortedlast(grid,bounded),1,length(grid)-1)
    return i,(bounded-grid[i])/(grid[i+1]-grid[i]),outside
end
function arbitrageur_predictive_weights(grid::ArbitrageurGrid,z::Float64,eta::Float64)
    zi,zw,zo=arbitrageur_axis_bracket(grid.z,z);ei,ew,eo=arbitrageur_axis_bracket(grid.eta,eta)
    nz=length(grid.z)
    indices=ntuple(k->begin dz=(k-1)%2;de=length(grid.eta)==1 ? 0 : (k-1)÷2;zi+dz+(ei+de-1)*nz end,4)
    weights=length(grid.eta)==1 ? (1-zw,zw,0.0,0.0) : ((1-zw)*(1-ew),zw*(1-ew),(1-zw)*ew,zw*ew)
    return indices,weights,max(zo,eo)
end
