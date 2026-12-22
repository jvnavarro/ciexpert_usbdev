class usbdev_min_length_out_transaction_vseq
    extends usbdev_random_length_out_transaction_vseq;

  `uvm_object_utils(usbdev_min_length_out_transaction_vseq)

  function new(string name = "usbdev_min_length_out_transaction_vseq");
    super.new(name);
  endfunction

  virtual task pre_start();
    super.pre_start();

    randomize_length = 1'b0;
    num_of_bytes = 0;
  endtask

endclass : usbdev_min_length_out_transaction_vseq
