(list (channel
        (name 'llama)
        (url "https://codeberg.org/agnes-li/llama-guix-channel")
        (introduction
         (make-channel-introduction
          "3551917add39ab35b827a2debc07bab5b40f5948"
          (openpgp-fingerprint
           "D670 E20E F827 1F5D 9736  EDAE A65C C1B7 5611 61A8")))
        (branch "main")
        (commit "ca2d9ee5aa7accc0d153f2de3ba20a8f2ac8b386"))
      (channel
        (name 'nonguix)
        (url "https://gitlab.com/nonguix/nonguix")
        (branch "master")
        (commit "63d83b22615e7a97a4fb0c3d9f6419e9a7fc4fe0")
        (introduction
         (make-channel-introduction
          "897c1a470da759236cc11798f4e0a5f7d4d59fbc"
          (openpgp-fingerprint
           "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5"))))
      (channel
        (name 'guix)
        (url "https://git.guix.gnu.org/guix.git")
        (introduction
         (make-channel-introduction
          "9edb3f66fd807b096b48283debdcddccfea34bad"
          (openpgp-fingerprint
           "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA")))
        (commit "5186c4109eafbb3999c80026b9a3c818144beab6")))
