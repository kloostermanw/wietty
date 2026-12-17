import Testing
import WiettyCore

@Suite struct RemoteAccessURLTests {
    @Test func theURLIsTheAddressThePortAndTheToken() {
        #expect(RemoteAccessURL.make(address: "192.0.2.7", port: 4100, token: "throwaway-token")
            == "http://192.0.2.7:4100/?token=throwaway-token")
    }

    @Test func noAddressIsNoURL() {
        #expect(RemoteAccessURL.make(address: nil, port: 4100, token: "throwaway-token") == nil)
    }
}
