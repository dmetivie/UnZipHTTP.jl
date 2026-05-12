using UnZipHTTP
using Test

@testset "UnZipHTTP.jl" begin
    test_zip = "https://knmi-ecad-assets-prd.s3.amazonaws.com/download/ECA_blend_tx.zip"
    rzf = RemoteZipFile(test_zip)
    infos = infolist(rzf)
    extract(rzf, "TX_STAID000001.txt")
    @test isfile("TX_STAID000001.txt")
    isfile("TX_STAID000001.txt") && rm("TX_STAID000001.txt") 
    
    extract(rzf, ["TX_STAID000001.txt", "TX_STAID000002.txt"])
    @test isfile("TX_STAID000001.txt")
    @test isfile("TX_STAID000002.txt")
    isfile("TX_STAID000001.txt") && rm("TX_STAID000001.txt")
    isfile("TX_STAID000002.txt") && rm("TX_STAID000002.txt")
end