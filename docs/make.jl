using UnzipHTTP
using Documenter

DocMeta.setdocmeta!(UnzipHTTP, :DocTestSetup, :(using UnzipHTTP); recursive=true)

makedocs(;
    modules=[UnzipHTTP],
    authors="Saul Pwanson, David Métivier <david.metivier@inrae.fr>",
    sitename="UnzipHTTP.jl",
    format=Documenter.HTML(;
        canonical="https://dmetivie.github.io/UnzipHTTP.jl",
        edit_link="master",
        assets=String[],
    ),
    pages=[
        "Home" => "index.md",
    ],
)

deploydocs(;
    repo="github.com/dmetivie/UnzipHTTP.jl",
    devbranch="master",
)
